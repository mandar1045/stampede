defmodule Stampede.Runner do
  @moduledoc false

  alias Stampede.{
    Baseline,
    Chaos,
    Dashboard,
    Limit,
    Metrics,
    Plan,
    Probe,
    Profile,
    Reporter,
    Result
  }

  alias Stampede.Thresholds
  alias Stampede.Runner.Driver

  @options [
    stages: nil,
    vus: 1,
    duration: nil,
    rate: nil,
    rate_stages: nil,
    max_vus: 1_000,
    graceful_stop: 0,
    thresholds: [],
    find_limit: nil,
    nodes: nil,
    probe: nil,
    profile: nil,
    chaos: nil,
    progress: false
  ]

  def run(scenario, opts) when is_atom(scenario) and is_list(opts) do
    {ci, opts} = Keyword.split(opts, [:repeat, :baseline, :regression])
    run = prepare_run(scenario, opts)

    result =
      case ci[:repeat] do
        nil ->
          execute(run, false)

        repeat when is_integer(repeat) and repeat > 0 ->
          repeat(run, repeat)

        other ->
          raise ArgumentError, "expected :repeat to be a positive integer, got: #{inspect(other)}"
      end

    with_baseline(result, run, ci[:baseline], ci[:regression])
  end

  # Runs it once to warm up, then `count` times, as one result of their
  # medians, so one slow run doesn't decide.
  defp repeat(run, count) do
    if run.limit || run.chaos != [] do
      raise ArgumentError, "expected :repeat without :find_limit or :chaos"
    end

    if run.opts[:progress], do: IO.puts("Warming up #{inspect(run.scenario)}")
    _warm_up = execute(run, false)

    results =
      for number <- 1..count do
        if run.opts[:progress], do: IO.puts("Run #{number} of #{count}")
        execute(run, false)
      end

    combined = Baseline.combine(results)
    thresholds = Thresholds.evaluate(run.thresholds, combined.metrics)
    %{combined | thresholds: thresholds, passed?: Enum.all?(thresholds, & &1.passed?)}
  end

  # Checks the result against a baseline run, with the thresholds relative
  # to it, and the default rule for the rest, `:regression` percent, 20 by
  # default. The baseline is a result, or a file of them written with --out.
  defp with_baseline(result, run, nil, _regression) do
    if run.relative == [],
      do: result,
      else: %{result | baseline: %{file: nil, checks: [], passed?: true}}
  end

  defp with_baseline(result, run, baseline, regression) do
    {file, runs} = baseline!(baseline)
    name = inspect(run.scenario)

    case Enum.find(runs, &(&1["scenario"] == name)) do
      nil ->
        %{result | baseline: %{file: file, checks: [], passed?: true}}

      base ->
        default = Baseline.percent!(if regression == nil, do: 20, else: regression)
        checks = Baseline.check(result, base, run.relative, default)

        checks =
          Enum.map(checks, &Map.update!(&1, :status, fn status -> Atom.to_string(status) end))

        passed? = not Enum.any?(checks, &(&1.status == "slower"))

        %{
          result
          | baseline: %{file: file, checks: checks, passed?: passed?},
            passed?: result.passed? and passed?
        }
    end
  end

  defp baseline!(%Result{} = result) do
    {nil, [result |> Reporter.to_json() |> JSON.decode!()]}
  end

  defp baseline!(path) when is_binary(path) do
    case File.read(path) do
      {:ok, json} -> {path, json |> JSON.decode!() |> List.wrap()}
      {:error, _reason} -> {path, []}
    end
  end

  defp baseline!(other) do
    raise ArgumentError,
          "expected :baseline to be a result, or the path of a file written with --out, got: " <>
            inspect(other)
  end

  # Every scenario is checked and set up before any of them starts, so they
  # all start together.
  def run_parallel([_ | _] = scenarios, opts) when is_list(opts) do
    scenarios
    |> Enum.map(&prepare_run(&1, opts))
    |> Enum.map(fn run -> Task.async(fn -> execute(run, true) end) end)
    |> Task.await_many(:infinity)
  end

  def run_parallel(other, _opts) do
    raise ArgumentError, "expected a non-empty list of scenarios, got: #{inspect(other)}"
  end

  defp prepare_run(scenario, opts) when is_atom(scenario) and is_list(opts) do
    Code.ensure_loaded!(scenario)

    if not function_exported?(scenario, :run, 1) do
      raise ArgumentError, "expected #{inspect(scenario)} to implement Stampede.Scenario"
    end

    given = opts

    opts =
      scenario
      |> default_options()
      |> Keyword.merge(opts, &merge_option/3)
      |> Keyword.validate!(@options)

    {thresholds, relative} = Baseline.split_thresholds(opts[:thresholds] || [])
    thresholds = Thresholds.normalize(thresholds)
    limit = if opts[:find_limit], do: Limit.new!(opts[:find_limit], thresholds)

    plan =
      Plan.from_options(if limit, do: Keyword.merge(opts, Limit.plan_options(limit)), else: opts)

    nodes = nodes!(opts[:nodes])
    Enum.each(nodes, &prepare!(&1, scenario))
    warn_limits(scenario, plan, nodes)
    graceful_stop = Plan.milliseconds!(opts[:graceful_stop])
    probe? = opts[:probe] not in [nil, []]
    profile = Profile.options!(opts[:profile], probe?, limit != nil, plan)
    chaos = chaos!(scenario, given[:chaos], opts, limit)
    data = if function_exported?(scenario, :setup, 1), do: scenario.setup(opts)

    %{
      scenario: scenario,
      opts: opts,
      plan: plan,
      thresholds: thresholds,
      limit: limit,
      nodes: nodes,
      graceful_stop: graceful_stop,
      profile: profile,
      chaos: chaos,
      relative: relative,
      data: data
    }
  end

  # A scenario's chaos actions are only taken when the run asks for them,
  # so running a scenario never breaks an app by surprise.
  defp chaos!(scenario, given, opts, limit) do
    own = Keyword.get(default_options(scenario), :chaos)

    if given in [nil, false] and own not in [nil, []] do
      IO.puts(
        :stderr,
        "Skipping the #{length(List.wrap(own))} chaos actions of #{inspect(scenario)}, " <>
          "run with --chaos, or chaos: true, to take them"
      )
    end

    actions = Chaos.new!(given, own, opts[:probe])

    if actions != [] and limit do
      raise ArgumentError, "expected :chaos without :find_limit, as chaos is run at a set load"
    end

    actions
  end

  defp execute(run, named?) do
    %{scenario: scenario, opts: opts, thresholds: thresholds, nodes: nodes} = run

    metadata = %{scenario: scenario, options: opts}
    :telemetry.execute([:stampede, :run, :start], %{system_time: System.system_time()}, metadata)
    started_at = System.monotonic_time()

    config = %{
      controller: self(),
      scenario: scenario,
      data: run.data,
      plan: run.plan,
      graceful_stop: run.graceful_stop,
      count: length(nodes)
    }

    # The run's own processes run at high priority, so that a node busy with
    # hundreds of thousands of VUs still collects reports and ends the run on
    # time, instead of stalling with them.
    priority = Process.flag(:priority, :high)
    printer = if opts[:progress], do: start_printer()
    probes = Probe.start(opts[:probe])

    # Apps that show runs in LiveDashboard see this one there. Only what the
    # page needs is sent, not the options, which can hold a lot of data.
    watchers = probes |> Map.values() |> Enum.map(& &1.node) |> Dashboard.watchers()

    Dashboard.forward(
      watchers,
      [:stampede, :run, :start],
      %{system_time: System.system_time()},
      %{
        scenario: scenario,
        options: [],
        planned: Plan.duration(run.plan)
      }
    )

    state =
      try do
        drivers = start_drivers(nodes, config)
        Enum.each(drivers, fn {pid, _driver} -> send(pid, :go) end)

        %{
          scenario: scenario,
          printer: printer,
          probes: probes,
          watchers: watchers,
          server: %{},
          server_rows: %{},
          lost: [],
          queues: [],
          profile: run.profile,
          windows: [],
          profiles: %{},
          marks: %{},
          statements: %{},
          pending_work: [],
          pending_profile: [],
          chaos: run.chaos,
          taken: [],
          recent: [],
          named?: named?,
          limit: run.limit,
          running: drivers,
          count: map_size(drivers),
          pending: %{},
          next_index: 0,
          timeline: [],
          last_at: 0,
          iterations: 0,
          errors: 0,
          finals: []
        }
        |> collect()
        |> flush(true)
      rescue
        exception ->
          Probe.stop(probes)
          reraise exception, __STACKTRACE__
      after
        stop_printer(printer)
        Process.flag(:priority, priority)
      end

    state = await_chaos(state)

    lost_done =
      for {_pid, rows} <- Map.take(state.server_rows, state.lost),
          do: Map.put(rows, :profiles, [])

    done = lost_done ++ Probe.stop(Map.drop(probes, state.lost), state.server_rows)
    # What came in after the run stopped listening: profiles that were under
    # way, and the last step's queries.
    state =
      for probe <- done, {ref, profile} <- Map.get(probe, :profiles, []), reduce: state do
        state -> add_profile(state, ref, profile)
      end

    state =
      for probe <- done, {index, data} <- Map.get(probe, :marks, []), reduce: state do
        state ->
          %{state | marks: Map.update(state.marks, index, [data], &[data | &1])}
      end

    state =
      for probe <- done, {index, statements} <- Map.get(probe, :statements, []), reduce: state do
        state -> %{state | statements: Map.put_new(state.statements, index, statements)}
      end

    duration = state.finals |> Enum.map(& &1.duration) |> Enum.max()

    rows =
      Enum.map(state.finals, & &1.rows)
      |> Kernel.++(Enum.map(done, & &1.rows))
      |> Metrics.merge()

    summary = Metrics.summary(rows, duration)
    messages = for {{:error_message, _key}, _message} = row <- rows, do: row

    timeline = Enum.reverse(state.timeline)
    profiles = state.profiles |> Map.values() |> Enum.concat()

    # The profiles of each step of a --find-limit run.
    windows =
      for %{ref: ref, step: index} <- state.windows, is_integer(index), into: %{} do
        {index, Map.get(state.profiles, ref, [])}
      end

    probed = %{
      probed?: map_size(probes) > 0,
      timeline: timeline,
      queues: state.queues,
      profiles: profiles,
      windows: windows,
      marks: state.marks,
      statements: state.statements,
      # Every node reads the same database, so one is enough.
      run_statements:
        Enum.find_value(done, [], fn probe ->
          Map.get(probe, :run_statements) not in [nil, []] && probe.run_statements
        end),
      queries: done |> Enum.map(& &1.queries) |> Metrics.merge(),
      requests:
        Enum.sum(
          for name <- ~w(server.http server.channel.event server.live.event),
              do: get_in(summary.metrics, [name, :count]) || 0
        ),
      duration: duration
    }

    result =
      Result.new(
        scenario,
        duration,
        summary,
        Thresholds.evaluate(thresholds, summary.metrics),
        timeline
      )
      |> with_limit(state.limit, probed)
      |> Map.put(
        :server,
        probes
        |> Probe.summary(state.timeline, state.queues, state.lost)
        |> Profile.server(probed)
      )

    result =
      if state.taken == [],
        do: result,
        else: %{
          result
          | chaos: Chaos.effects(state.taken, timeline, chaos_metric(result), messages)
        }

    measurements = %{duration: System.monotonic_time() - started_at}

    metadata = %{scenario: scenario, result: result}
    :telemetry.execute([:stampede, :run, :stop], measurements, metadata)
    Dashboard.forward(state.watchers, [:stampede, :run, :stop], measurements, metadata)

    result
  end

  # A run that looked for its limit passes when it found one. Its thresholds
  # were checked step by step, so the steps tell how it went.
  # What tells whether the users were back to before: how long tracked
  # messages took, if any, or the timing a threshold judges, or the most
  # telling one the run has.
  @chaos_metrics ~w(delivery.latency channel.push channel.join live.join http.request ws.connect iteration)

  defp chaos_metric(result) do
    judged = for %{metric: name} <- result.thresholds, do: name

    Enum.find(["delivery.latency" | judged] ++ @chaos_metrics, "iteration", fn name ->
      match?(%{type: :timing}, result.metrics[name])
    end)
  end

  defp with_limit(result, nil, _probed), do: result

  defp with_limit(result, limit, probed) do
    limit = Limit.summary(limit)
    limit = if probed.probed?, do: Profile.steps(limit, probed), else: limit
    %{result | limit: limit, thresholds: [], passed?: Limit.passed?(limit)}
  end

  # `:find_limit` options given to a run add to the scenario's own, so that
  # `--find-limit --up-to 500` keeps the scenario's other settings.
  defp merge_option(:find_limit, defaults, true) when is_list(defaults), do: defaults

  defp merge_option(:find_limit, defaults, given) when is_list(defaults) and is_list(given),
    do: Keyword.merge(defaults, given)

  defp merge_option(_key, _default, given), do: given

  defp default_options(scenario) do
    if function_exported?(scenario, :options, 0), do: scenario.options(), else: []
  end

  defp nodes!(nil), do: [node()]

  defp nodes!([_ | _] = nodes) do
    nodes = Enum.uniq(nodes)

    if nodes != [node()] and not Node.alive?() do
      raise ArgumentError,
            "expected this node to be named to reach other nodes, " <>
              "start it with --sname or --name"
    end

    for node <- nodes, node != node() do
      if not is_atom(node) or Node.ping(node) != :pong do
        raise ArgumentError, "could not connect to node #{inspect(node)}"
      end
    end

    nodes
  end

  defp nodes!(other) do
    raise ArgumentError, "expected :nodes to be a non-empty list of nodes, got: #{inspect(other)}"
  end

  # Every node runs Stampede and the scenario. A scenario compiled to a .beam
  # file is loaded on the nodes that do not have it yet.
  # A VU that holds a connection takes about two processes and an open file
  # or two, so a big run can hit the limits of a node long before running out
  # of memory or CPU, and fail halfway with errors that don't say why.
  defp warn_limits(scenario, plan, nodes) do
    vus = ceil(Plan.peak_vus(plan) / length(nodes))

    for node <- nodes do
      %{processes: processes, files: files} =
        if node == node(), do: limits(), else: :erpc.call(node, __MODULE__, :limits, [])

      if vus * 2 > processes or vus * 2 > files do
        IO.warn(
          "#{inspect(scenario)} can run up to #{Reporter.amount(vus, :vus)} VUs on #{node}, " <>
            "which allows #{Reporter.amount(processes, :vus)} processes and " <>
            "#{Reporter.amount(files, :vus)} open files. A VU that holds a connection takes " <>
            "about two of each, so the run may fail. Raise them with " <>
            ~s(--erl "+P 4000000" and ulimit -n),
          []
        )
      end
    end
  end

  # The open files are the BEAM's port limit, or what the OS allows if that's
  # lower. The BEAM doesn't report the OS limit, but a shell it starts shares
  # it.
  @doc false
  def limits do
    ports = :erlang.system_info(:port_limit)

    files =
      with {:unix, _name} <- :os.type(),
           {limit, _rest} <- Integer.parse(to_string(:os.cmd(~c"ulimit -n"))) do
        min(limit, ports)
      else
        _other -> ports
      end

    %{processes: :erlang.system_info(:process_limit), files: files}
  end

  defp prepare!(node, _scenario) when node == node(), do: :ok

  defp prepare!(node, scenario) do
    case :erpc.call(node, Application, :ensure_all_started, [:stampede]) do
      {:ok, _apps} ->
        :ok

      {:error, reason} ->
        raise ArgumentError, "could not start Stampede on #{node}: #{inspect(reason)}"
    end

    if not :erpc.call(node, Code, :ensure_loaded?, [scenario]) do
      case :code.get_object_code(scenario) do
        {^scenario, binary, file} ->
          {:module, ^scenario} = :erpc.call(node, :code, :load_binary, [scenario, file, binary])

        :error ->
          raise ArgumentError, "#{inspect(scenario)} is not available on #{node}"
      end
    end

    :ok
  end

  defp start_drivers(nodes, config) do
    nodes
    |> Enum.with_index()
    |> Map.new(fn {node, index} ->
      config = Map.put(config, :index, index)

      {:ok, pid} =
        if node == node(),
          do: Driver.start(config),
          else: :erpc.call(node, Driver, :start, [config])

      {pid, {node, Process.monitor(pid)}}
    end)
  end

  defp collect(%{running: running} = state) when map_size(running) == 0, do: state

  defp collect(state) do
    running = state.running
    probes = state.probes

    receive do
      {:interval, pid, interval} when is_map_key(running, pid) ->
        state |> add_interval(interval) |> flush(false) |> collect()

      {:probe, pid, sample} when is_map_key(probes, pid) ->
        collect(put_in(state.server[pid], sample))

      {:probe_queues, pid, queues} when is_map_key(probes, pid) ->
        queues = Enum.map(queues, &Map.put(&1, :at, state.last_at))
        collect(%{state | queues: queues ++ state.queues})

      {:probe_work, pid, work} when is_map_key(probes, pid) ->
        collect(%{state | pending_work: [work | state.pending_work]})

      {:probe_profile, pid, ref, profile} when is_map_key(probes, pid) ->
        collect(add_profile(state, ref, profile))

      {:chaos_done, index, outcome} ->
        collect(chaos_done(state, index, outcome))

      {:probe_statements, pid, index, statements} when is_map_key(probes, pid) ->
        collect(%{state | statements: Map.put_new(state.statements, index, statements)})

      {:probe_mark, pid, index, data} when is_map_key(probes, pid) ->
        collect(%{
          state
          | marks: Map.update(state.marks, index, [data], &[data | &1])
        })

      {:probe_rows, pid, rows} when is_map_key(probes, pid) ->
        collect(put_in(state.server_rows[pid], rows))

      # The app went down, which is worth knowing, so the run goes on to show
      # what that did.
      {:DOWN, _monitor, :process, pid, _reason} when is_map_key(probes, pid) ->
        server = Map.delete(state.server, pid)
        collect(%{state | server: server, lost: [pid | state.lost]})

      {:done, pid, final} when is_map_key(running, pid) ->
        {{_node, monitor}, running} = Map.pop!(running, pid)
        Process.demonitor(monitor, [:flush])
        collect(%{state | running: running, finals: [final | state.finals]})

      {:DOWN, _monitor, :process, pid, reason} when is_map_key(running, pid) ->
        for {other, _driver} <- running, other != pid, do: send(other, :stop)
        {node, _monitor} = Map.fetch!(running, pid)
        raise "lost the VUs on #{node}: #{inspect(reason)}"
    end
  end

  defp add_interval(state, interval) do
    entry =
      Map.get(state.pending, interval.index, %{reports: 0, at: 0, vus: 0, busy: 0.0, rows: %{}})

    # A second is as busy as the busiest node was.
    entry = %{
      reports: entry.reports + 1,
      at: max(entry.at, interval.at),
      vus: entry.vus + interval.vus,
      busy: max(entry.busy, interval.busy),
      rows: Map.merge(entry.rows, interval.delta, fn _key, left, right -> left + right end)
    }

    %{state | pending: Map.put(state.pending, interval.index, entry)}
  end

  # Turns each second into a point of the timeline once every node reported
  # it, or at the end of the run, whatever was reported.
  defp flush(state, all?) do
    with {:ok, entry} <- Map.fetch(state.pending, state.next_index),
         true <- all? or entry.reports == state.count do
      state
      |> Map.update!(:pending, &Map.delete(&1, state.next_index))
      |> Map.update!(:next_index, &(&1 + 1))
      |> add_point(entry)
      |> flush(all?)
    else
      _incomplete -> state
    end
  end

  defp add_point(state, entry) do
    state = check_limit(state, entry)
    summary = Metrics.summary(entry.rows, entry.at - state.last_at)
    point = %{at: entry.at, vus: entry.vus, busy: entry.busy, metrics: summary.metrics}

    point =
      point
      |> with_server(state.server)
      |> with_probed(:work, state.pending_work, &Profile.merge_work/1)
      |> with_probed(:profile, state.pending_profile, &live_profile/1)
      |> with_profiling(state.windows)

    {state, point} = take_chaos(state, entry, point)
    state = %{state | pending_work: [], pending_profile: []} |> maybe_profile(entry.at)
    iterations = state.iterations + Metrics.count(entry.rows, "iteration")
    errors = state.errors + Metrics.count(entry.rows, "iteration.errors")

    metadata = %{scenario: state.scenario, interval: point}
    :telemetry.execute([:stampede, :run, :interval], %{vus: entry.vus}, metadata)
    Dashboard.forward(state.watchers, [:stampede, :run, :interval], %{vus: entry.vus}, metadata)

    if state.printer do
      name = if state.named?, do: "  #{inspect(state.scenario)}", else: ""

      print(
        state,
        "#{seconds(entry.at)}#{name}  vus: #{entry.vus}  iterations: #{iterations}  " <>
          "errors: #{errors}  load test busy: #{round(entry.busy * 100)}%"
      )
    end

    %{
      state
      | timeline: [point | state.timeline],
        last_at: entry.at,
        iterations: iterations,
        errors: errors
    }
  end

  # The latest of what the probes saw. They keep their own time, so it's as
  # close to this second as they've reported.
  defp with_server(point, server) when map_size(server) == 0, do: point

  defp with_server(point, server) do
    Map.put(point, :server, server |> Map.values() |> Probe.merge_samples())
  end

  # What the probes sent since the last second, on this second only.
  defp with_probed(point, _key, [], _merge), do: point

  defp with_probed(point, key, list, merge) do
    Map.update(point, :server, %{key => merge.(list)}, &Map.put(&1, key, merge.(list)))
  end

  # The top of a profile, for a dashboard to show as soon as it's in.
  defp live_profile(raws) do
    case raws |> Profile.merge() |> Profile.summary() do
      nil -> nil
      profile -> %{profile | stacks: [], functions: Enum.take(profile.functions, 10)}
    end
  end

  # Seconds during a profile are marked, as profiling costs the app some CPU.
  defp with_profiling(point, windows) do
    if profiled?(windows, point.at), do: Map.put(point, :profiled?, true), else: point
  end

  defp profiled?(windows, at) do
    Enum.any?(windows, fn window -> at > window.from and at - 1_000 < window.to - 100 end)
  end

  defp add_profile(state, _ref, nil), do: state

  defp add_profile(state, ref, profile) do
    %{
      state
      | profiles: Map.update(state.profiles, ref, [profile], &[profile | &1]),
        pending_profile: [profile | state.pending_profile]
    }
  end

  # Counts each second towards the windows of the actions taken, and takes
  # those that are due, on the second they're due, which is marked.
  defp take_chaos(%{chaos: [], taken: []} = state, _entry, point), do: {state, point}

  defp take_chaos(state, entry, point) do
    taken =
      for action <- state.taken do
        if entry.at > action.at and entry.at <= action.until + 100 do
          %{
            action
            | rows: Map.merge(action.rows, entry.rows, fn _key, a, b -> a + b end),
              seconds: action.seconds + 1
          }
        else
          action
        end
      end

    recent =
      [{entry.at, entry.rows} | state.recent]
      |> Enum.filter(fn {at, _rows} -> at > entry.at - Chaos.before() end)

    {due, later} = Enum.split_with(state.chaos, &(&1.at <= entry.at))

    if due == [] do
      {%{state | taken: taken, recent: recent}, point}
    else
      runner = self()

      before =
        recent
        |> Enum.map(&elem(&1, 1))
        |> Enum.reduce(%{}, &Map.merge(&1, &2, fn _k, a, b -> a + b end))

      # A window ends where the next action's starts.
      taken = for action <- taken, do: %{action | until: min(action.until, entry.at)}

      new =
        for action <- due do
          Task.start(fn -> send(runner, {:chaos_done, action.index, Chaos.run(action)}) end)

          if state.printer do
            print(state, "  chaos #{seconds(entry.at)}  #{action.description}")
          end

          until =
            case later do
              [next | _] -> min(next.at, entry.at + Chaos.window())
              [] -> entry.at + Chaos.window()
            end

          Map.merge(action, %{
            at: entry.at,
            until: until,
            rows: %{},
            seconds: 0,
            before_rows: before,
            before_seconds: length(recent),
            outcome: nil
          })
        end

      point = Map.put(point, :chaos, Enum.map(due, & &1.description))
      {%{state | chaos: later, taken: taken ++ new, recent: recent}, point}
    end
  end

  defp chaos_done(state, index, outcome) do
    taken =
      for action <- state.taken,
          do: if(action.index == index, do: %{action | outcome: outcome}, else: action)

    %{state | taken: taken}
  end

  # Actions still under way when the run ends are waited for.
  defp await_chaos(state) do
    if Enum.any?(state.taken, &(&1.outcome == nil)) do
      receive do
        {:chaos_done, index, outcome} -> state |> chaos_done(index, outcome) |> await_chaos()
      after
        15_000 ->
          taken =
            for action <- state.taken do
              if action.outcome,
                do: action,
                else: %{action | outcome: %{ok?: false, detail: "didn't finish"}}
            end

          %{state | taken: taken}
      end
    else
      state
    end
  end

  # Asks the probes to profile the app at the end of each step's hold, or at
  # the times given.
  defp maybe_profile(%{profile: nil} = state, _at), do: state
  defp maybe_profile(state, _at) when is_map_key(state, :wrapped), do: state
  defp maybe_profile(state, _at) when map_size(state.probes) == 0, do: state

  defp maybe_profile(%{profile: %{at: :steps}, limit: %Limit{} = limit} = state, at) do
    index = limit.index
    {_from, to} = Limit.window(limit)
    duration = Limit.profile_for(limit, state.profile.for)

    if duration && at >= to - duration && not Enum.any?(state.windows, &(&1.step == index)) do
      request_profile(state, at, duration, index)
    else
      state
    end
  end

  defp maybe_profile(%{profile: %{at: [time | times]}} = state, at) when at >= time do
    state = request_profile(state, at, state.profile.for, nil)
    maybe_profile(put_in(state.profile.at, times), at)
  end

  defp maybe_profile(state, _at), do: state

  defp request_profile(state, at, duration, step) do
    ref = make_ref()

    for {pid, _probe} <- state.probes,
        pid not in state.lost,
        do: send(pid, {:profile, ref, duration})

    window = %{ref: ref, step: step, from: at, to: at + duration}
    %{state | windows: [window | state.windows]}
  end

  # Once a step fails, the drivers wrap up, and later seconds are not checked.
  defp check_limit(%{limit: %Limit{} = limit} = state, entry)
       when not is_map_key(state, :wrapped) do
    server_busy = state.server |> Map.values() |> Enum.map(& &1.busy) |> Enum.max(fn -> 0.0 end)

    server =
      case Map.values(state.server) do
        [] -> %{}
        samples -> Probe.merge_samples(samples)
      end

    added =
      if profiled?(state.windows, entry.at),
        do: Limit.skip_second(limit, entry.at, state.lost != []),
        else:
          Limit.add_second(
            limit,
            entry.at,
            entry.rows,
            entry.busy,
            server_busy,
            state.lost != [],
            server
          )

    state = mark_step(state, limit, elem(added, 1))

    case added do
      {:continue, new_limit} ->
        print_step(state, limit, new_limit)
        %{state | limit: new_limit}

      {:stop, new_limit} ->
        print_step(state, limit, new_limit)
        for {pid, _driver} <- state.running, do: send(pid, :wrap_up)
        state |> Map.put(:limit, new_limit) |> Map.put(:wrapped, true)
    end
  end

  defp check_limit(state, _entry), do: state

  # Tells the probes a step is over, so they send what it did to the queries.
  defp mark_step(state, old, new) do
    if length(new.steps) > length(old.steps) do
      for {pid, _probe} <- state.probes, pid not in state.lost, do: send(pid, {:mark, old.index})
    end

    state
  end

  defp print_step(%{printer: printer} = state, old, %Limit{steps: [step | _]} = new)
       when printer != nil and length(new.steps) > length(old.steps) do
    name = if state.named?, do: "  #{inspect(state.scenario)}", else: ""
    status = if step.passed?, do: "held", else: "over the limit"
    amount = Reporter.amount(step.target, new.by)
    unit = if new.by == :vus, do: "VUs", else: "iterations/s"
    print(state, "   step#{name}  #{amount} #{unit}: #{status}")
  end

  defp print_step(_state, _old, _new), do: :ok

  # Progress is printed by a process of its own, since a console slowed down
  # by a busy node would otherwise hold up the run with it.
  defp start_printer, do: spawn_link(&printer/0)

  defp printer do
    receive do
      {:print, line} ->
        IO.puts(line)
        printer()

      {:stop, from} ->
        send(from, {:printed, self()})
    end
  end

  defp print(state, line), do: send(state.printer, {:print, line})

  defp stop_printer(nil), do: :ok

  defp stop_printer(printer) do
    send(printer, {:stop, self()})

    receive do
      {:printed, ^printer} -> :ok
    end
  end

  defp seconds(milliseconds) do
    String.pad_leading(:erlang.float_to_binary(milliseconds / 1000, decimals: 1) <> "s", 7)
  end
end
