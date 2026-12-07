defmodule Stampede.Crowd do
  @moduledoc """
  Records how real users move through an app, and replays a crowd like
  them.

  A scenario written by hand, or recorded from one person, sends every VU
  down the same path. Real users don't: most read, a few post, and each
  pauses for as long as they like. `record/2` watches the app's own users,
  from Phoenix's and LiveView's telemetry, and builds a model of them: which
  step follows which, how long they pause before each, and how many arrive
  each minute. `to_scenario/3` writes a scenario that walks that model, and
  `walk/3` is what it calls.

  The easiest way in is `mix stampede.crowd`, then `mix stampede.gen.crowd`.

  Only names are kept: routes as the router has them, such as
  `/posts/:id`, LiveView events by their view and event, channel topics up to
  their first `:`, and the keys of what was sent, never the values. Sessions
  are told apart by a hash, salted for this recording only, and the hashes
  never leave the app's node. The model holds no user data. See the
  "Recording a crowd" guide.
  """

  alias Stampede.Probe
  alias Stampede.Probe.Crowd, as: Recorder

  @pauses [10, 25, 50, 75, 90]
  @bucket 1.1

  @doc """
  Records the users of the app on `node` for a while, and returns their
  model.

  ## Options

    * `:for` - how long to record, required. Recording stops then on the
      app's node, even if this node went away
    * `:sample` - the share of sessions to follow, from 0 to 1, `0.1` by
      default
    * `:idle` - how long a session can go without a step before it's over,
      30 minutes by default
    * `:progress` - a function called every 10 seconds with what's been
      recorded so far, as a map of `:events`, `:sessions` and `:active`
  """
  @spec record(node(), keyword()) :: map()
  def record(node, opts) do
    opts = Keyword.validate!(opts, [:for, sample: 0.1, idle: [minute: 30], progress: nil])

    duration =
      case opts[:for] do
        nil -> raise ArgumentError, "expected :for, how long to record"
        duration -> Stampede.Plan.milliseconds!(duration)
      end

    sample = opts[:sample]

    if not (is_number(sample) and sample > 0 and sample <= 1) do
      raise ArgumentError,
            "expected :sample to be more than 0 and at most 1, got: #{inspect(sample)}"
    end

    idle = Stampede.Plan.milliseconds!(opts[:idle])
    prepared = Probe.prepare(node)

    try do
      per_10_000 = max(round(sample * 10_000), 1)

      pid =
        case call(node, :start, [self(), duration, per_10_000, idle]) do
          {:ok, pid} -> pid
          {:error, reason} -> raise ArgumentError, "could not record on #{node}: #{reason}"
        end

      wait(pid, node, duration, opts[:progress])

      case call(node, :stop, [pid]) do
        {:ok, rows} -> model(rows, sample, duration)
        {:error, reason} -> raise "the recording on #{node} failed: #{reason}"
      end
    after
      Probe.release(prepared)
    end
  end

  defp wait(pid, node, duration, progress) do
    deadline = System.monotonic_time(:millisecond) + duration

    Stream.repeatedly(fn -> min(10_000, deadline - System.monotonic_time(:millisecond)) end)
    |> Stream.take_while(&(&1 > 0))
    |> Enum.each(fn wait ->
      Process.sleep(wait)
      if progress, do: progress.(call(node, :progress, [pid]))
    end)
  end

  defp call(node, function, args) when node == node(), do: apply(Recorder, function, args)
  defp call(node, function, args), do: :erpc.call(node, Recorder, function, args, 60_000)

  ## The model

  @doc false
  # Turns the recorder's rows into the model, as plain maps and lists that
  # go through JSON as they are.
  def model(rows, sample, duration) do
    counts = for {{:t, from, to}, count} <- rows, do: {name(from), name(to), count}

    pauses =
      for {{:p, from, to, bucket}, count} <- rows, do: {{name(from), name(to)}, bucket, count}

    pauses =
      pauses
      |> Enum.group_by(&elem(&1, 0), fn {_key, bucket, count} -> {bucket, count} end)
      |> Map.new(fn {key, buckets} -> {key, quantiles(buckets)} end)

    transitions =
      counts
      |> Enum.group_by(&elem(&1, 0))
      |> Map.new(fn {from, tos} ->
        total = tos |> Enum.map(&elem(&1, 2)) |> Enum.sum()

        nexts =
          tos
          |> Enum.sort_by(fn {_from, to, count} -> {-count, to} end)
          |> Enum.map(fn {_from, to, count} ->
            %{"to" => to, "count" => count, "p" => count / total}
            |> put_pause(Map.get(pauses, {from, to}))
          end)

        {from, nexts}
      end)

    {start, transitions} = Map.pop(transitions, "start", [])
    lengths = for {{:length, steps}, count} <- rows, do: {steps, count}
    arrivals = for {{:arrival, minute}, count} <- rows, into: %{}, do: {minute, count}
    minutes = max(ceil(duration / 60_000), 1)

    per_minute =
      for minute <- 0..(minutes - 1), do: round(Map.get(arrivals, minute, 0) / sample)

    sessions = value(rows, :sessions)

    %{
      "version" => 1,
      "seconds" => div(duration, 1_000),
      "sample" => sample,
      "sessions" => sessions,
      "events" => value(rows, :events),
      "ignored" => value(rows, :ignored),
      # Sessions followed from the middle, as they started before the recording.
      "already_going" => value(rows, :already_going),
      # The CPU it took to follow a step, timed on the app's node.
      "step_cost_us" => value(rows, :step_cost) / 1_000,
      "steps" => for({{:step, name}, info} <- rows, into: %{}, do: {name, stringify(info)}),
      "start" => Enum.map(start, &Map.take(&1, ["to", "count", "p"])),
      "transitions" => transitions,
      "lengths" => length_quantiles(lengths),
      "arrivals" => per_minute,
      "rate" => sessions / sample / max(duration / 1_000, 1)
    }
  end

  defp value(rows, key) do
    case List.keyfind(rows, key, 0) do
      {^key, value} -> value
      nil -> 0
    end
  end

  defp name(:start), do: "start"
  defp name(:end), do: "end"
  defp name(name), do: name

  defp put_pause(next, nil), do: next
  defp put_pause(next, pause), do: Map.put(next, "pause", pause)

  # The pauses at the 10th, 25th, 50th, 75th and 90th percentiles, in
  # milliseconds, from buckets 10% apart.
  defp quantiles(buckets) do
    buckets = Enum.sort(buckets)
    total = buckets |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    for percent <- @pauses do
      rank = max(ceil(percent / 100 * total), 1)

      buckets
      |> Enum.reduce_while(0, fn {bucket, count}, seen ->
        if seen + count >= rank, do: {:halt, {:bucket, bucket}}, else: {:cont, seen + count}
      end)
      |> case do
        {:bucket, 0} -> 0
        {:bucket, bucket} -> round(:math.pow(@bucket, bucket - 0.5))
      end
    end
  end

  defp length_quantiles([]), do: %{"p50" => 0, "p90" => 0, "p99" => 0, "max" => 0}

  defp length_quantiles(lengths) do
    sorted = Enum.sort(lengths)
    total = sorted |> Enum.map(&elem(&1, 1)) |> Enum.sum()

    at = fn quantile ->
      rank = max(ceil(quantile * total), 1)

      Enum.reduce_while(sorted, 0, fn {steps, count}, seen ->
        if seen + count >= rank, do: {:halt, steps}, else: {:cont, seen + count}
      end)
    end

    %{
      "p50" => at.(0.5),
      "p90" => at.(0.9),
      "p99" => at.(0.99),
      "max" => sorted |> List.last() |> elem(0)
    }
  end

  defp stringify(%{} = map),
    do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)

  defp stringify(value), do: value

  ## Writing a scenario

  @doc """
  Writes a scenario that walks `model`, as the source code of a module named
  `module`, with the model read from `model_path` relative to the scenario's
  own file.

  ## Options

    * `:base_url` - where the app is, `"http://localhost:4000"` by default
    * `:scale` - how many times the recorded users to send, `1` by default
    * `:duration` - how long to run, 5 minutes by default
  """
  @spec to_scenario(map(), module() | String.t(), String.t(), keyword()) :: String.t()
  def to_scenario(model, module, model_path, opts \\ []) do
    opts =
      Keyword.validate!(opts, base_url: "http://localhost:4000", scale: 1, duration: [minute: 5])

    name = if is_atom(module), do: inspect(module), else: module
    base = String.trim_trailing(opts[:base_url], "/")
    scale = opts[:scale]
    rate = Float.round(model["rate"] * scale, 2)
    steps = model["steps"] |> Enum.sort_by(&elem(&1, 0))

    values =
      steps
      |> Enum.flat_map(fn {_name, info} -> params(info["route"]) end)
      |> Enum.uniq()
      |> Enum.sort()

    topics = for({_name, %{"topic" => topic}} <- steps, do: topic) |> Enum.uniq() |> Enum.sort()

    source = """
    defmodule #{name} do
      use Stampede.Scenario

    #{comment("Generated by mix stampede.gen.crowd from #{integer(model["sessions"])} sessions recorded over #{minutes(model["seconds"])}, #{share(model["sample"])}. Each iteration is one visitor, who goes from step to step as the recorded ones did, with their pauses. Visitors arrive at #{rate} a second, #{scale}x the rate recorded.")}
      #
    #{comment("The recording kept the names of routes, events and topics, never the values in them. Where a step needs one, it says CHANGE_ME.")}

    #{attributes(steps, base)}
      @model Path.join(__DIR__, #{inspect(model_path)})

      @impl true
      def options do
        [rate: #{rate}, duration: #{inspect(opts[:duration])}, max_vus: #{max_vus(rate)}]
      end

      @impl true
      def setup(_opts), do: Stampede.Crowd.load!(@model)

      @impl true
      def run(vu) do
        # Each visitor is someone new, with a browser of their own.
        Stampede.HTTP.clear_cookies()
        state = Stampede.Crowd.walk(vu.data, %{}, &step/2)
        if view = state[:view], do: Stampede.LiveView.close(view)
      end

    #{Enum.map_join(steps, "\n", &step_code/1)}
      # A step that needs a page or a channel the visitor doesn't have yet.
      defp step(_step, state), do: state
    #{handled_code(steps)}#{values_code(values)}#{topics_code(topics)}end
    """

    Code.format_string!(source) |> IO.iodata_to_binary() |> Kernel.<>("\n")
  end

  # Where the app is, for the kinds of steps the model has: pages and
  # requests need @base, and channels @socket.
  defp attributes(steps, base) do
    kinds = MapSet.new(steps, fn {_name, info} -> info["kind"] end)

    [
      if(Enum.any?(["http", "live"], &(&1 in kinds)), do: "  @base #{inspect(base)}"),
      if("join" in kinds,
        do: "  @socket #{inspect(String.replace_prefix(base, "http", "ws"))}"
      )
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  # Text as comment lines that fit in the scenario.
  defp comment(text) do
    text
    |> String.split(" ")
    |> Enum.reduce([[]], fn word, [line | lines] ->
      if line != [] and String.length(Enum.join([word | line], " ")) > 72,
        do: [[word], line | lines],
        else: [[word | line] | lines]
    end)
    |> Enum.reverse()
    |> Enum.map_join("\n", fn words -> "  # " <> (words |> Enum.reverse() |> Enum.join(" ")) end)
  end

  defp step_code({name, %{"kind" => "http", "method" => "GET", "route" => route}}) do
    """
      defp step(#{inspect(name)}, state) do
        {:ok, _response} = Stampede.HTTP.get(@base <> #{path(route)}, cookies: true)
        state
      end
    """
  end

  defp step_code({name, %{"kind" => "http", "method" => method} = info}) do
    function = String.downcase(method)

    call =
      "Stampede.HTTP.#{function}(@base <> #{path(info["route"] || "/")}, cookies: true, form: %{})"

    """
      # #{method} requests send what the recording didn't keep. Fill in what
      # it sends, or leave it out. A form, with the page's CSRF token:
      #
      #     {:ok, _response} = #{call}
      defp step(#{inspect(name)}, state), do: state
    """
  end

  defp step_code({name, %{"kind" => "live", "route" => route}}) do
    """
      defp step(#{inspect(name)}, state) do
        if view = state[:view], do: Stampede.LiveView.close(view)
        {:ok, view} = Stampede.LiveView.connect(@base <> #{path(route)}, cookies: true)
        Map.put(state, :view, view)
      end
    """
  end

  defp step_code({name, %{"kind" => "patch", "route" => route}}) do
    """
      defp step(#{inspect(name)}, %{view: view} = state) do
        {:ok, view} = Stampede.LiveView.patch(view, #{path(route)})
        %{state | view: view}
      end
    """
  end

  defp step_code({name, %{"kind" => "event", "event" => event} = info}) do
    params = info["params"] || %{}
    kind = event_kind(params)
    payload = params |> Map.delete("_target") |> payload()
    arguments = if kind == "click" and payload == %{}, do: "", else: ", " <> literal(payload)

    """
      defp step(#{inspect(name)}, %{view: view} = state) do
        {:ok, _reply} = handled(Stampede.LiveView.#{kind}(view, #{inspect(event)}#{arguments}))
        state
      end
    """
  end

  defp step_code({name, %{"kind" => "join", "topic" => topic} = info}) do
    path = info["path"] || "/socket"

    """
      defp step(#{inspect(name)}, state) do
        socket = state[:socket] || elem(Stampede.Channels.connect(@socket <> #{inspect(path)}), 1)
        topic = topic(#{inspect(topic)})
        {:ok, _reply} = Stampede.Channels.join(socket, topic)
        state |> Map.put(:socket, socket) |> Map.update(:topics, %{#{inspect(topic)} => topic}, &Map.put(&1, #{inspect(topic)}, topic))
      end
    """
  end

  defp step_code({name, %{"kind" => "push", "topic" => topic, "event" => event} = info}) do
    payload = payload(info["params"] || %{})

    """
      defp step(#{inspect(name)}, %{socket: socket, topics: %{#{inspect(topic)} => topic}} = state) do
        Stampede.Channels.cast(socket, topic, #{inspect(event)}, #{literal(payload)})
        state
      end
    """
  end

  defp step_code({name, _info}), do: "  # #{name} isn't written yet.\n"

  defp handled_code(steps) do
    if Enum.any?(steps, &match?({_name, %{"kind" => "event"}}, &1)) do
      """

        # A LiveView that goes to another page after an event, as after saving
        # a form, did what it should, and the visitor's next step goes on from
        # there.
        defp handled({:error, {redirect, _to}}) when redirect in [:live_redirect, :redirect],
          do: {:ok, nil}

        defp handled(result), do: result
      """
    else
      ""
    end
  end

  defp values_code([]), do: ""

  defp values_code(values) do
    clauses =
      Enum.map_join(
        values,
        "\n",
        &"  defp value(#{inspect(&1)}), do: Integer.to_string(Enum.random(1..100))"
      )

    """

      # Values for the routes' parameters. CHANGE_ME to ones that exist in your app.
    #{clauses}
    """
  end

  defp topics_code([]), do: ""

  defp topics_code(topics) do
    clauses =
      Enum.map_join(topics, "\n", fn template ->
        prefix = String.trim_trailing(template, "*")

        "  defp topic(#{inspect(template)}), do: #{inspect(prefix)} <> Integer.to_string(Enum.random(1..100))"
      end)

    """

      # Which topic to join for each. CHANGE_ME to ones your app has.
    #{clauses}
    """
  end

  # A route as an expression, with each parameter filled by value/1.
  defp path(route) do
    parts =
      route
      |> String.split("/")
      |> Enum.map(fn
        ":" <> param -> "\#{value(#{inspect(param)})}"
        "*" <> param -> "\#{value(#{inspect(param)})}"
        part -> part
      end)

    ~s(") <> Enum.join(parts, "/") <> ~s(")
  end

  defp params(nil), do: []

  defp params(route) do
    for part <- String.split(route, "/"), match?(":" <> _, part) or match?("*" <> _, part) do
      String.slice(part, 1..-1//1)
    end
  end

  defp event_kind(%{"_target" => _target}), do: "change"
  defp event_kind(params) when map_size(params) == 0, do: "click"
  defp event_kind(%{"value" => _value}), do: "click"
  defp event_kind(_params), do: "submit"

  defp payload(shape) do
    Map.new(shape, fn
      {key, %{} = nested} -> {key, payload(nested)}
      {key, "number"} -> {key, 1}
      {key, "boolean"} -> {key, true}
      {key, "list"} -> {key, []}
      {key, _string_or_other} -> {key, "CHANGE_ME"}
    end)
  end

  defp literal(term), do: Macro.to_string(Macro.escape(term))

  defp max_vus(rate), do: max(ceil(rate * 120), 100)

  defp integer(number), do: Stampede.Reporter.amount(number, :vus)

  defp minutes(seconds) when seconds < 120, do: "#{seconds} seconds"
  defp minutes(seconds), do: "#{div(seconds, 60)} minutes"

  defp share(sample) when sample >= 1, do: "every one of them"

  defp share(sample) do
    percent = Float.round(sample * 100, 1)
    percent = if percent == trunc(percent), do: trunc(percent), else: percent
    "#{percent}% of all of them"
  end

  ## Walking it

  @doc """
  Reads a model written by `mix stampede.crowd`, ready for `walk/3`.
  """
  @spec load!(Path.t()) :: map()
  def load!(path), do: path |> File.read!() |> JSON.decode!() |> prepare()

  @doc false
  def prepare(%{"transitions" => transitions, "start" => start} = model) do
    cap = max(2 * (get_in(model, ["lengths", "max"]) || 0), 50)

    %{
      start: cumulative(start),
      next: Map.new(transitions, fn {from, nexts} -> {from, cumulative(nexts)} end),
      cap: cap
    }
  end

  defp cumulative(nexts) do
    nexts
    |> Enum.map_reduce(0.0, fn next, sum ->
      sum = sum + next["p"]
      {{sum, next["to"], next["pause"]}, sum}
    end)
    |> elem(0)
  end

  @doc """
  Walks `model` as one user: from a first step, as often as recorded users
  began there, to the next, as often as they went there, pausing for as long
  as they did, until a step where they left. Calls `fun` with each step's
  name and `state`, and passes on what it returns. Returns the last state.
  """
  @spec walk(map(), term(), (String.t(), term() -> term())) :: term()
  def walk(model, state, fun) do
    {step, _pause} = pick(model.start)
    walk(model, step, state, fun, 1)
  end

  defp walk(model, step, state, fun, count) do
    state = fun.(step, state)

    case Map.get(model.next, step, []) do
      [] ->
        state

      nexts ->
        case pick(nexts) do
          {"end", _pause} ->
            state

          {_next, _pause} when count >= model.cap ->
            state

          {next, pause} ->
            Process.sleep(pause(pause))
            walk(model, next, state, fun, count + 1)
        end
    end
  end

  defp pick(nexts) do
    roll = :rand.uniform() * (nexts |> List.last() |> elem(0))
    {_sum, to, pause} = Enum.find(nexts, List.last(nexts), &(elem(&1, 0) >= roll))
    {to, pause}
  end

  # A pause between the recorded 10th and 90th percentiles, as often as
  # those between them were.
  defp pause(nil), do: 0

  defp pause(quantiles) do
    points = Enum.zip([10, 25, 50, 75, 90], quantiles)
    roll = 10 + :rand.uniform() * 80

    points
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.find_value(fn [{p1, v1}, {p2, v2}] ->
      if roll <= p2, do: round(v1 + (v2 - v1) * (roll - p1) / (p2 - p1))
    end)
    |> Kernel.||(List.last(quantiles))
  end
end
