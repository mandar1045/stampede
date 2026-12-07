defmodule Stampede.Reporter do
  @moduledoc """
  Formats a `Stampede.Result` for the terminal, as JSON or as an HTML page.
  """

  alias Stampede.Result

  @timing_stats [:mean, :p50, :p90, :p95, :p99, :max]

  @doc """
  Returns a summary of `result`, with a line per metric followed by the
  checks, the thresholds and the most frequent errors, if there are any.
  """
  @spec format(Result.t()) :: String.t()
  def format(%Result{} = result) do
    {checks, metrics} = Enum.split_with(result.metrics, &match?({_name, %{type: :check}}, &1))

    IO.iodata_to_binary([
      "#{inspect(result.scenario)} ran for #{seconds(result.duration)}#{runs_note(result)}\n",
      metrics(metrics, checks),
      checks(checks),
      delivery(result.metrics),
      chaos(result.chaos, result.metrics),
      server(result.server),
      busy(busy_warning(result)),
      limit(result.limit),
      thresholds(result.thresholds),
      baseline(result.baseline),
      errors(result.errors)
    ])
  end

  # Shared with the HTML report.
  @doc false
  def runs_note(%Result{runs: runs}) when runs > 1,
    do: ", #{runs} times after a warm-up, with the median of each number"

  def runs_note(_result), do: ""

  defp baseline(nil), do: []

  defp baseline(%{checks: [], file: file}) do
    ["\n  baseline\n    nothing to compare with", if(file, do: " in #{file}", else: ""), "\n"]
  end

  defp baseline(%{checks: checks, file: file}) do
    lines =
      for check <- checks do
        status =
          case check.status do
            "pass" -> "pass "
            "slower" -> "FAIL "
            "maybe_slower" -> "maybe"
            "no_baseline" -> "new  "
          end

        ["    ", status, "  ", baseline_check(check), "\n"]
      end

    ["\n  baseline", if(file, do: " (#{file})", else: ""), "\n" | lines]
  end

  # Shared with the HTML report.
  @doc false
  def baseline_check(%{status: "no_baseline"} = check) do
    "#{check.metric} #{check.stat} isn't in the baseline"
  end

  def baseline_check(check) do
    range =
      case check.range do
        [low, high] -> ", #{milliseconds(low)} to #{milliseconds(high)} over the runs"
        nil -> ""
      end

    verdict =
      case check.status do
        "slower" -> ", slower in every run"
        "maybe_slower" -> ", over the limit, but not in every run"
        "pass" -> ""
      end

    "#{check.metric} #{check.stat} #{milliseconds(check.value)}#{range}, baseline " <>
      "#{milliseconds(check.base)}, at most +#{decimal_short(check.change)}% " <>
      "(#{milliseconds(check.limit)})#{verdict}"
  end

  defp decimal_short(number) do
    if number == trunc(number), do: Integer.to_string(trunc(number)), else: decimal(number)
  end

  @doc """
  Returns `result` as JSON, with every metric, the timeline, the thresholds
  and the errors.

  Timings are in milliseconds and rates per second, as in `Stampede.Result`.
  """
  @spec to_json(Result.t()) :: String.t()
  def to_json(%Result{} = result) do
    result
    |> Map.from_struct()
    |> Map.update!(:scenario, &inspect/1)
    |> JSON.encode!()
  end

  @doc """
  Reads results back from the JSON that `to_json/1`, or `mix stampede.run
  --out`, wrote, so they can be reported again, such as with `to_html/1`.

  Takes one result or a list of them, and always returns a list. Meant for
  your own files, as it makes atoms of the names in them.
  """
  @spec from_json(String.t()) :: [Result.t()]
  def from_json(json) when is_binary(json) do
    json
    |> JSON.decode!()
    |> List.wrap()
    |> Enum.map(&result_from_json/1)
  end

  # Metrics, Postgres's waits and its settings are keyed by their own names,
  # which stay strings. Everything else is keyed by a field.
  @named_keys ["metrics", "waits", "database_waits", "settings", "database_settings", "spread"]
  @atom_values ["type", "stat", "by"]

  defp result_from_json(%{} = map) do
    fields = from_json_value(map, nil)
    scenario = Module.concat([fields.scenario])
    struct!(Result, %{fields | scenario: scenario})
  end

  defp from_json_value(%{} = map, parent) when parent in @named_keys do
    Map.new(map, fn {key, value} -> {key, from_json_value(value, nil)} end)
  end

  defp from_json_value(%{} = map, _parent) do
    Map.new(map, fn
      {key, value} when key in @atom_values and is_binary(value) ->
        {String.to_atom(key), String.to_atom(value)}

      {key, value} ->
        {String.to_atom(key), from_json_value(value, key)}
    end)
  end

  defp from_json_value(list, parent) when is_list(list),
    do: Enum.map(list, &from_json_value(&1, parent))

  defp from_json_value(value, _parent), do: value

  @doc """
  Returns `results` as an HTML page, with charts of their timelines, along
  with the tables of `format/1`.

  The page is a single file that needs nothing else to open, so it can be
  kept as a CI artifact or shared as is.
  """
  @spec to_html(Result.t() | [Result.t()]) :: String.t()
  def to_html(%Result{} = result), do: to_html([result])
  def to_html(results) when is_list(results), do: Stampede.Reporter.HTML.render(results)

  @doc """
  Returns a badge for a run with `:find_limit`, as an SVG image in the
  style of shields.io, saying how much load it held, such as "load tested |
  1,200 VUs".

      File.write!("loadtest/badge.svg", Stampede.Reporter.to_badge(result))

  Raises `ArgumentError` for a run without `:find_limit`.
  """
  @spec to_badge(Result.t()) :: String.t()
  def to_badge(%Result{limit: %{} = limit}) do
    value =
      case limit do
        %{value: nil, steps: [step | _]} -> "under " <> amount(step.target, limit.by)
        %{value: value, up_to?: true} -> amount(value, limit.by) <> "+"
        %{value: value} -> amount(value, limit.by)
      end

    right = value <> if(limit.by == :vus, do: " VUs", else: "/s")
    color = if limit.value, do: "#6b46a8", else: "#9f9f9f"
    Stampede.Reporter.Badge.render("load tested", right, color)
  end

  def to_badge(%Result{}) do
    raise ArgumentError, "expected the result of a run with :find_limit"
  end

  defp metrics([], []), do: "\n  no metrics were recorded\n"
  defp metrics([], _checks), do: []

  defp metrics(metrics, _checks) do
    header = ["metric", "count", "rate/s" | Enum.map(@timing_stats, &Atom.to_string/1)]

    rows =
      for {name, summary} <- Enum.sort(metrics) do
        [name, Integer.to_string(summary.count), decimal(summary.rate) | timing_cells(summary)]
      end

    ["\n" | table([header | rows])]
  end

  defp timing_cells(%{type: :timing} = summary) do
    Enum.map(@timing_stats, &milliseconds(Map.fetch!(summary, &1)))
  end

  defp timing_cells(_counter), do: []

  defp checks([]), do: []

  defp checks(checks) do
    lines =
      for {name, check} <- Enum.sort(checks) do
        passed = :erlang.float_to_binary(check.passed / check.count * 100, decimals: 1) <> "%"
        "    #{String.pad_leading(passed, 6)}  #{name} (#{check.passed} of #{check.count})\n"
      end

    ["\n  checks\n" | lines]
  end

  # Lost and missed are worth saying even when they're zero, as that's the
  # answer most runs that track messages are after.
  defp delivery(%{"delivery.received" => received} = metrics) do
    count = fn name -> get_in(metrics, ["delivery." <> name, :count]) || 0 end

    rejoin =
      case metrics["channel.rejoin"] || metrics["ws.reconnect"] do
        nil -> ""
        rejoin -> ", rejoined in #{milliseconds(rejoin.p95)} at p95"
      end

    [
      "\n  delivery\n    #{integer(received.count)} tracked messages received: ",
      "#{integer(count.("lost"))} lost, #{integer(count.("missed"))} missed while ",
      "disconnected#{rejoin}, #{integer(count.("duplicates"))} duplicates, ",
      "#{integer(count.("reordered"))} out of order\n"
    ]
  end

  defp delivery(_metrics), do: []

  defp chaos(nil, _metrics), do: []
  defp chaos([], _metrics), do: []

  defp chaos(actions, metrics) do
    lines =
      for action <- actions do
        [
          "    ",
          String.pad_leading(seconds(action.at), 7),
          "  ",
          action.action,
          if(action.ok?, do: ": ", else: ", which failed: "),
          action.detail,
          "\n             ",
          chaos_effects(action, metrics),
          "\n"
        ]
      end

    ["\n  chaos\n" | lines]
  end

  # Shared with the HTML report.
  @doc false
  def chaos_effects(action, metrics) do
    rejoin =
      case action.rejoin do
        %{p95: p95, max: max} ->
          ["rejoined in #{milliseconds(p95)} at p95 (max #{milliseconds(max)})"]

        nil ->
          []
      end

    delivery =
      if Map.has_key?(metrics, "delivery.received"),
        do: ["#{integer(action.lost)} lost, #{integer(action.missed)} missed while away"],
        else: []

    errors =
      case action.errors do
        0 ->
          ["no errors"]

        errors ->
          kinds =
            Enum.map_join(action.error_kinds, ", ", fn error ->
              message = String.trim(error.message)

              message =
                if String.length(message) > 90,
                  do: String.slice(message, 0, 90) <> "...",
                  else: message

              "#{error.count}x #{message}"
            end)

          ["#{integer(errors)} errors" <> if(kinds != "", do: " (#{kinds})", else: "")]
      end

    timing =
      case {action.before, action.after} do
        {before, later} when is_number(before) and is_number(later) ->
          ["#{action.metric} p95 #{milliseconds(before)} before, #{milliseconds(later)} after"]

        _missing ->
          []
      end

    recovered =
      case action.recovered_in do
        nil -> ["not back to before within #{seconds(action.seconds * 1_000)}"]
        ms -> ["back to before in #{seconds(ms)}"]
      end

    dropped =
      if action.disconnects > 0,
        do: ["#{integer(action.disconnects)} connections dropped"],
        else: []

    Enum.join(dropped ++ rejoin ++ delivery ++ errors ++ timing ++ recovered, ", ")
  end

  defp server(nil), do: []

  defp server(server) do
    queues =
      for %{length: length, process: process} <- server.queues do
        "      #{integer(length)}  #{process}\n"
      end

    [
      "\n  server\n    #{Enum.join(server.nodes, ", ")} at its busiest: schedulers ",
      "#{percent(server.busy)} busy, #{bytes(server.memory)} of memory, ",
      "#{integer(server.processes)} processes, run queue #{integer(server.run_queue)}\n",
      schedulers(Map.get(server, :schedulers)),
      work(Map.get(server, :work)),
      profile(Map.get(server, :profile)),
      queries(Map.get(server, :queries)),
      database(Map.get(server, :database)),
      pool(Map.get(server, :pool)),
      lost(server),
      if(queues != [], do: ["    longest message queues\n" | queues], else: [])
    ]
  end

  defp schedulers(nil), do: []

  defp schedulers(shares) do
    ["    scheduler time: ", scheduler_states(shares), "\n"]
  end

  # Shared with the HTML report.
  @doc false
  def scheduler_states(shares) do
    [
      {:code, "running code"},
      {:gc, "garbage collecting"},
      {:ports, "in ports"},
      {:io, "checking I/O"},
      {:spinning, "spinning"},
      {:other, "other, mostly spinning while waiting for work"},
      {:sleep, "sleeping"}
    ]
    |> Enum.flat_map(fn {state, words} ->
      case shares[state] do
        share when is_number(share) and share >= 0.005 -> ["#{percent(share)} #{words}"]
        _small -> []
      end
    end)
    |> Enum.join(", ")
  end

  defp work(%{kinds: [_ | _] = kinds} = work) do
    shown =
      for %{kind: kind, share: share, processes: processes} <- Enum.take(kinds, 3),
          share >= 0.01 do
        "#{percent(share)} #{kind} (#{processes(processes)})"
      end

    if shown == [],
      do: [],
      else: [
        "    work by kind of process#{if work.estimated?, do: ", from a sample", else: ""}: ",
        Enum.join(shown, ", "),
        "\n"
      ]
  end

  defp work(_none), do: []

  defp processes(1), do: "1 process"
  defp processes(count), do: "#{integer(count)} processes"

  # Processes that are each busy for a moment at a time are mostly caught
  # waiting, and a profile of them says that rather than nothing at all.
  defp profile(%{functions: _} = profile) do
    cond do
      not Stampede.Profile.enough_samples?(profile) ->
        waiting =
          if profile.idle > 0, do: ", caught waiting #{integer(profile.idle)} times", else: ""

        [
          "    where the busiest processes were: #{profile_size(profile)}, too few to say#{waiting}\n"
        ]

      profile.functions == [] ->
        []

      true ->
        profile_lines(profile)
    end
  end

  defp profile(_none), do: []

  defp profile_lines(%{functions: functions} = profile) do
    lines =
      for function <- Enum.take(functions, 3), function.self >= 0.01 do
        [
          "      ",
          String.pad_leading(percent(function.self), 4),
          "  ",
          function_name(function),
          "\n"
        ]
      end

    [
      "    where the busiest processes were, from #{profile_size(profile)}:\n",
      lines
    ]
  end

  # Shared with the HTML report.
  @doc false
  def profile_size(profile) do
    windows = if profile.windows == 1, do: "1 profile", else: "#{profile.windows} profiles"
    "#{windows}, #{integer(profile.samples)} samples of up to #{processes(profile.processes)}"
  end

  # Shared with the HTML report.
  @doc false
  def function_name(function) do
    line = if function[:line], do: " (#{function.line})", else: ""

    case function do
      %{caller: caller} when is_binary(caller) ->
        caller_line = if function[:caller_line], do: " (#{function.caller_line})", else: ""
        "#{function.function}, called from #{caller}#{caller_line}"

      _own ->
        function.function <> line
    end
  end

  defp queries([_ | _] = queries) do
    lines =
      for query <- Enum.take(queries, 3) do
        per =
          case query[:per_request] do
            nil -> ""
            times -> String.pad_leading(per_request(times), 5) <> " per request  "
          end

        [
          "      ",
          String.pad_leading(milliseconds(query.p95), 9),
          " p95  ",
          String.pad_leading(integer(query.count), 9),
          "x  ",
          per,
          String.slice(query.query, 0, 90),
          if(String.length(query.query) > 90, do: "...", else: ""),
          "\n"
        ]
      end

    ["    queries that took the most time:\n", lines]
  end

  defp queries(_none), do: []

  defp database(nil), do: []

  defp database(database) do
    wal =
      case Map.get(database, :wal) do
        nil -> ""
        wal -> ", #{decimal(wal / 1_000_000)} MB of WAL/s"
      end

    settings =
      case database_settings(Map.get(database, :settings)) do
        nil -> []
        settings -> "    postgres settings: #{settings}\n"
      end

    [
      "    database at its busiest: #{integer(round(database.commits))} commits/s, " <>
        "#{integer(round(database.writes))} rows written/s, #{integer(round(database.reads))} " <>
        "rows read/s, #{integer(database.connections)} connections#{wal}\n",
      settings
    ]
  end

  defp pool(nil), do: []

  defp pool(pool) do
    "    database pool of #{pool.size}: queries waited up to #{milliseconds(pool.wait_ms)} " <>
      "for a connection\n"
  end

  defp lost(%{lost: [_ | _] = lost}),
    do: "    went down during the run: #{Enum.join(lost, ", ")}\n"

  defp lost(_server), do: []

  # Shared with the HTML report.
  @doc false
  def bytes(bytes), do: "#{decimal(bytes / 1_000_000_000)} GB"

  defp busy(nil), do: []
  defp busy(warning), do: ["\n  warning\n    ", warning, "\n"]

  # Past this, the load test's own delays show up in its timings.
  @busy 0.9

  # Shared with the HTML report.
  @doc false
  def busy_warning(%Result{timeline: timeline}) do
    case for %{busy: busy} <- timeline, busy >= @busy, do: busy do
      [] ->
        nil

      busy ->
        "The load test was #{percent(Enum.max(busy))} busy at most, and 90% or more " <>
          "for #{length(busy)}s, so timings from then include its own delays. " <>
          "Spread the load over more machines to measure the server alone."
    end
  end

  defp percent(fraction), do: "#{round(fraction * 100)}%"

  defp limit(nil), do: []

  defp limit(limit) do
    columns =
      case limit.steps do
        [step | _] -> Enum.map(step.thresholds, &{&1.metric, &1.stat})
        [] -> []
      end

    header = [unit(limit.by) | Enum.map(columns, fn {metric, stat} -> "#{metric} #{stat}" end)]

    rows =
      for step <- limit.steps do
        values =
          for threshold <- step.thresholds do
            if threshold.value == nil,
              do: "no samples",
              else: stat(threshold.stat, threshold.value)
          end

        [amount(step.target, limit.by) | values] ++ [if(step.passed?, do: "pass", else: "FAIL")]
      end

    ["\n  limit\n    ", limit_headline(limit), "\n\n" | table([header ++ ["status"] | rows])]
  end

  # Shared with the HTML report.
  @doc false
  def limit_headline(limit) do
    unit = unit(limit.by)

    headline =
      cond do
        limit.value == nil ->
          step = limit.failed
          "Didn't hold the first step, #{amount(step.target, limit.by)} #{unit}: #{why(step)}"

        limit.up_to? ->
          "Held #{amount(limit.value, limit.by)} #{unit}, the most it was asked to try"

        true ->
          step = limit.failed

          "Held #{amount(limit.value, limit.by)} #{unit}. " <>
            "At #{amount(step.target, limit.by)} #{unit}, #{why(step)}"
      end

    headline =
      if limit.min && limit.value && limit.value < limit.min,
        do: headline <> ", under the minimum of #{amount(limit.min, limit.by)} #{unit}",
        else: headline

    case limit.failed do
      # Everything else that step can say comes from the server being gone.
      %{server_lost?: true} ->
        headline <> ". The server went down during that step"

      %{busy: busy} when busy >= @busy ->
        headline <>
          ". The load test was #{percent(busy)} busy at that step, so the limit may be " <>
          "its own rather than the server's"

      %{} = step ->
        Enum.map_join([headline | diagnosis(step) ++ inside(step, limit.steps)], ". ", & &1)

      nil ->
        headline
    end
  end

  # Below this, waiting for a connection from the pool isn't worth a mention.
  @pool_wait 50
  # Postgres has to be waiting on one thing this often to say it was the limit.
  @database_share 0.4

  # What the probes saw at the step that failed, as sentences.
  defp diagnosis(step) do
    server =
      if Map.get(step, :server_busy, 0) >= @busy,
        do: "The server's schedulers were #{percent(step.server_busy)} busy at that step"

    pool =
      if Map.get(step, :pool_wait, 0) >= @pool_wait,
        do:
          "Queries waited up to #{milliseconds(step.pool_wait)} for one of the database " <>
            "pool's #{step.pool_size} connections"

    database = database_wait(step)

    database_limit =
      if (pool || database) && step[:server_busy] && step.server_busy < 0.5,
        do:
          "The app's schedulers were only #{percent(step.server_busy)} busy, so the " <>
            "database was the limit, not the app"

    advice = if pool || database, do: database_advice(step, pool != nil), else: []

    Enum.reject([server, pool, database, database_limit], &is_nil/1) ++ advice
  end

  # Postgres ships with these sized for a small machine, which holds a big one back.
  @small_machine_settings ~w(shared_buffers effective_cache_size work_mem random_page_cost max_wal_size)

  # What to change, from the settings the probe read when the run started.
  defp database_advice(%{database_settings: %{} = settings} = step, pool_waited?) do
    pool =
      with true <- pool_waited?,
           %{value: value} <- settings["max_connections"],
           {max, ""} <- Integer.parse(value),
           size when is_integer(size) and size < max <- step[:pool_size] do
        "Postgres allows #{max} connections, so the pool can grow past #{size}"
      else
        _ -> nil
      end

    defaults =
      for name <- @small_machine_settings, match?(%{default: true}, settings[name]) do
        "#{name} (#{settings[name].value})"
      end

    defaults =
      if defaults != [],
        do:
          "Postgres still has its default #{and_join(defaults)}, which suit a small machine, " <>
            "so tuning them may raise this limit"

    Enum.reject([pool, defaults], &is_nil/1)
  end

  defp database_advice(_step, _pool_waited?), do: []

  defp and_join([one]), do: one
  defp and_join(list), do: Enum.join(Enum.drop(list, -1), ", ") <> " and " <> List.last(list)

  # Shared with the HTML report.
  @doc false
  def database_settings(settings) when map_size(settings) > 0 do
    shown =
      for name <- @small_machine_settings ++ ~w(max_connections synchronous_commit),
          %{value: value, default: default} <- [settings[name]] do
        "#{name} #{value}" <> if(default, do: " (default)", else: "")
      end

    if shown != [], do: Enum.join(shown, ", ")
  end

  def database_settings(_settings), do: nil

  defp database_wait(%{database_waits: waits, database_seconds: seconds})
       when map_size(waits) > 0 and seconds > 0 do
    total = waits |> Map.values() |> Enum.sum()
    {wait, count} = Enum.max_by(waits, &elem(&1, 1))

    # Only when queries were really waiting on it, a query or more at a time.
    if total / seconds >= 1 and count / total >= @database_share do
      case wait do
        "running" -> "Postgres was mostly busy running queries"
        wait -> "Postgres was mostly waiting on #{wait_name(wait)}#{wait_reason(wait)}"
      end
    end
  end

  defp database_wait(_step), do: nil

  # One process doing most of the work runs on one scheduler at a time,
  # however many the app has.
  @one_process 0.5

  # Running the same query this many times for each request is worth a word.
  @repeated 5

  # What the probe saw inside the app at the step that failed: a process
  # that did most of the work, the function the busiest processes were in,
  # the query that slowed down the most, and the longest queue.
  defp inside(step, steps) do
    work =
      case step[:work] do
        %{kinds: [%{processes: 1, share: share, kind: kind} | _]} when share >= @one_process ->
          "One process, #{kind}, did #{percent(share)} of the app's work, and a process only " <>
            "runs on one scheduler at a time"

        _other ->
          nil
      end

    function =
      case Stampede.Profile.hot_function(step[:profile]) do
        nil ->
          nil

        hot ->
          "The busiest processes spent #{percent(hot.self)} of their work in #{function_name(hot)}"
      end

    repeated = Enum.find(step[:queries] || [], &(Map.get(&1, :per_request, 0) >= @repeated))

    n_plus_one =
      if repeated do
        from = if repeated[:caller], do: ", from #{repeated.caller},", else: ""

        "The query #{short_query(repeated.query)}#{from} ran #{per_request(repeated.per_request)} " <>
          "times per request, which is often an N+1: a query for each row, where one query " <>
          "for all of them would do"
      end

    query =
      case Stampede.Profile.slowest_growing(steps, step) do
        nil ->
          nil

        %{query: same} = growth when repeated != nil and same == repeated.query ->
          "It went from #{milliseconds(growth.from)} to #{milliseconds(growth.to)} at p95"

        growth ->
          "The query #{short_query(growth.query)} went from #{milliseconds(growth.from)} to " <>
            "#{milliseconds(growth.to)} at p95"
      end

    queue =
      case step[:queues] do
        [%{length: length, process: process} | _] ->
          "#{process} had #{integer(length)} messages waiting"

        _none ->
          nil
      end

    Enum.reject([work, function, n_plus_one, query, queue], &is_nil/1)
  end

  defp short_query(query) do
    if String.length(query) > 120, do: String.slice(query, 0, 120) <> "...", else: query
  end

  # Shared with the HTML report.
  @doc false
  def per_request(times) when times >= 10, do: integer(round(times))
  def per_request(times), do: :erlang.float_to_binary(times / 1, decimals: 1)

  defp wait_name(wait), do: wait |> String.split(":", parts: 2) |> List.last()

  defp wait_reason(wait) do
    [type, name] = String.split(wait, ":", parts: 2)

    cond do
      String.contains?(String.downcase(name), "wal") ->
        ", writing its log to disk before each commit"

      name == "DataFileRead" ->
        ", reading table data from disk"

      type == "Lock" ->
        ", which is a lock held by another query"

      name in ["BufferMapping", "BufferContent"] ->
        ", contention on its shared buffers"

      type == "IO" ->
        ", disk I/O"

      true ->
        ""
    end
  end

  defp why(step) do
    step.thresholds
    |> Enum.reject(& &1.passed?)
    |> Enum.map_join(" and ", fn threshold ->
      value =
        if threshold.value == nil,
          do: "had no samples",
          else: "was #{stat(threshold.stat, threshold.value)}"

      "#{threshold.metric} #{threshold.stat} #{value}, over #{stat(threshold.stat, threshold.limit)}"
    end)
  end

  defp unit(:vus), do: "VUs"
  defp unit(:rate), do: "iterations/s"

  @doc false
  def amount(value, :vus), do: integer(value)
  def amount(value, :rate) when value == trunc(value), do: integer(trunc(value))
  def amount(value, :rate), do: decimal(value)

  defp integer(number) do
    number
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/\d{3}(?=\d)/, "\\0,")
    |> String.reverse()
  end

  defp thresholds([]), do: []

  defp thresholds(thresholds) do
    lines =
      for threshold <- thresholds do
        status = if threshold.passed?, do: "pass", else: "FAIL"

        "    #{status}  #{threshold.metric} #{threshold.stat} <= " <>
          "#{stat(threshold.stat, threshold.limit)} (#{actual(threshold)})\n"
      end

    ["\n  thresholds\n" | lines]
  end

  defp errors([]), do: []

  defp errors(errors) do
    lines = for error <- Enum.take(errors, 5), do: "    #{error.count}x #{error.message}\n"
    ["\n  errors\n" | lines]
  end

  defp actual(%{value: nil}), do: "no samples"
  defp actual(%{stat: stat, value: value}), do: stat(stat, value)

  # Shared with the HTML report and mix stampede.compare.
  @doc false
  def stat(stat, value) when stat in [:count, :failed], do: to_string(value)
  def stat(:failed_rate, value), do: decimal(value)
  def stat(:rate, value), do: decimal(value) <> "/s"
  def stat(_timing, value), do: milliseconds(value)

  @doc false
  def table(rows) do
    widths =
      for row <- rows, {cell, index} <- Enum.with_index(row), reduce: %{} do
        widths -> Map.update(widths, index, String.length(cell), &max(&1, String.length(cell)))
      end

    for row <- rows do
      cells =
        for {cell, index} <- Enum.with_index(row) do
          if index == 0,
            do: String.pad_trailing(cell, widths[index]),
            else: String.pad_leading(cell, widths[index])
        end

      ["  ", Enum.join(cells, "  "), "\n"]
    end
  end

  @doc false
  def milliseconds(value) when value < 1, do: "#{round(value * 1000)}µs"
  def milliseconds(value) when value < 1000, do: decimal(value) <> "ms"
  def milliseconds(value), do: decimal(value / 1000) <> "s"

  @doc false
  def seconds(milliseconds), do: :erlang.float_to_binary(milliseconds / 1000, decimals: 1) <> "s"

  @doc false
  def decimal(number), do: :erlang.float_to_binary(number / 1, decimals: 2)
end
