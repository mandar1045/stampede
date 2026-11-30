defmodule Stampede do
  @moduledoc """
  Load testing for Elixir and Phoenix applications.

  A load test is a module that implements `Stampede.Scenario`. Stampede starts
  virtual users (VUs), each one a process that calls the scenario's
  `c:Stampede.Scenario.run/1` over and over, moves the number of running VUs
  through the stages you configured, and records how long things take.

      defmodule MyApp.Load.Lobby do
        use Stampede.Scenario

        @impl true
        def options do
          [
            stages: [{[second: 30], 1_000}, {[minute: 1], 1_000}, {[second: 10], 0}],
            thresholds: [{"channel.join", p95: 250}, {"iteration.errors", count: 0}]
          ]
        end

        @impl true
        def run(_vu) do
          {:ok, socket} = Stampede.Channels.connect("ws://localhost:4000/socket")
          {:ok, _reply} = Stampede.Channels.join(socket, "room:lobby")
          {:ok, _reply} = Stampede.Channels.push(socket, "room:lobby", "ping")
          Process.sleep(1_000)
        end
      end

  Run it with `mix stampede.run`, or from code:

      result = Stampede.run(MyApp.Load.Lobby)
      IO.puts(Stampede.Reporter.format(result))

  ## Metrics

  Every metric has a name and is a timing, a counter or a check. Stampede
  records these on its own:

    * `"iteration"` - how long each successful `c:Stampede.Scenario.run/1` took
    * `"iteration.errors"` - iterations that raised, threw or exited
    * `"iterations.dropped"` - iterations a `:rate` run could not start
      because all of its `:max_vus` were busy
    * `"vu.crashes"` - VUs that crashed and had to be replaced
    * the request metrics listed in `Stampede.HTTP`
    * the connection and channel metrics listed in `Stampede.Channels`
    * the page, join and event metrics listed in `Stampede.LiveView`
    * the connection and message metrics listed in `Stampede.WebSocket`

  Record your own with `measure/2`, `record/3`, `increment/2` and `check/2`.
  Timings, counters and checks share one set of names.

  Timings are counted in buckets that grow by 2% each, so every percentile
  in a `Stampede.Result` is within 1% of the exact value, however many samples
  the run collected.

  ## Telemetry

  Stampede emits these `:telemetry` events:

    * `[:stampede, :run, :start]` - with the `:system_time` as measurement,
      and the `:scenario` and its `:options` as metadata
    * `[:stampede, :run, :interval]` - every second, with the number of busy
      `:vus` as measurement, and the `:scenario` and the `:interval`, a point
      of `Stampede.Result`'s timeline, as metadata
    * `[:stampede, :run, :stop]` - with the `:duration` as measurement, and
      the `:scenario` and its `:result` as metadata
    * `[:stampede, :timing]` - for every timing recorded, with its
      `:duration` as measurement and its `:name` as metadata
    * `[:stampede, :counter]` - for every counter incremented, with the
      `:count` added as measurement and its `:name` as metadata
    * `[:stampede, :check]` - for every check, with a `:count` of 1 as
      measurement, and its `:name` and whether it `:passed?` as metadata

  Durations are in native time units, as usual for telemetry. The run events
  are emitted on the node that called `run/2` or `run_parallel/2`, the others
  on the node that recorded them.
  """

  alias Stampede.Metrics

  @doc """
  Runs `scenario` and returns a `Stampede.Result`.

  Options given here take precedence over the ones returned by the
  scenario's `c:Stampede.Scenario.options/0`.

  ## Options

    * `:stages` - a list of `{duration, target}` tuples. Each stage moves the
      number of running VUs in a straight line from the previous target,
      starting at zero, to `target` over `duration`. A stage with no duration
      jumps to its target right away.

    * `:vus` and `:duration` - run a constant number of VUs, 1 by default,
      for `duration` instead of going through stages. `vus: 100, duration:
      [minute: 1]` is the same as `stages: [{0, 100}, {[minute: 1], 100}]`.

    * `:rate` and `:duration` - start `rate` iterations per second for
      `duration`, however long they take, instead of keeping a number of VUs
      busy. Unlike VUs that wait for their last iteration to finish, a rate
      keeps the pressure on a server that slows down, which is how real
      traffic behaves. Rates can be fractions, such as `0.5`.

    * `:rate_stages` - like `:stages`, but each target is a rate.

    * `:max_vus` - how many iterations a `:rate` run may have in progress at
      once. VUs are started as needed and reused once they finish an
      iteration. When all of them are busy, iterations are dropped and counted
      as `"iterations.dropped"`. Defaults to `1_000`.

    * `:graceful_stop` - how long a VU that is no longer needed, because
      of a ramp down or the end of the run, may take to finish its current
      iteration. Iterations that finish in time are recorded, while the rest
      are stopped. Defaults to `0`, stopping them at once, so a VU that loops
      forever does not hold up the run.

    * `:thresholds` - a list of `{metric, limits}` tuples, such as
      `{"channel.join", p95: 250, max: 1_000}`. Each limit is the highest
      value the statistic may have for the run to pass. Timings have `:min`,
      `:mean`, `:p50`, `:p90`, `:p95`, `:p99` and `:max`, in milliseconds.
      Checks have `:failed` and `:failed_rate`, from 0 to 1. Every metric has
      `:count` and `:rate`, per second. Thresholds on a timing with no samples
      fail, while counters and checks with no samples are zero.

    * `:find_limit` - instead of a fixed load, finds the most load the
      `:thresholds` allow. The load goes up a step at a time, ramping then
      holding each step, and the thresholds are checked over each whole step,
      ramp included, so VUs that connect once and stay count where they
      joined. The run ends at the first step that fails, and the result's `:limit` holds
      the highest load that passed. Takes `true`, or a keyword list of:
      * `:by` - `:vus` (the default) or `:rate`, in iterations per second
      * `:start` - the first step's load, `:step` by default
      * `:step` - how much each step adds, `50` by default
      * `:up_to` - the most load to try, `10_000` by default
      * `:ramp` - how long each step takes to reach its load, 5 seconds by
        default
      * `:hold` - how long each step holds its load, 30 seconds by default,
        and at least 2
      * `:min` - the lowest limit that counts as passing, for CI

      The next step can start in the moment before the step that failed is
      checked, so the load briefly goes past the limit before the run ends.
      This option is new in v1.2, and its options and report may still
      change.

    * `:nodes` - the nodes to run the VUs on, `[node()]` by default. VUs and
      rates are split evenly between them, and their metrics are merged.
      Every node must be connected and able to run Stampede and the
      scenario's code, for example because it was started from the same
      project. A scenario compiled to a `.beam` file is loaded on the nodes
      that miss it.

    * `:probe` - the nodes of the application under test, to see what happens
      inside it during the run, as one node or a list. This node must be able
      to connect to them, with the same cookie. The application needs no
      changes: an agent runs there during the run, and goes away after it.
      The result then has how busy its schedulers were, its memory, its
      processes, its run queue and its longest message queues, and these
      metrics, timed by the application itself:
      * `"server.http"` - HTTP requests, from `Plug.Telemetry`
      * `"server.channel.join"` and `"server.channel.event"`
      * `"server.live.mount"` and `"server.live.event"`
      * `"server.ecto.query"` and `"server.ecto.queue"`, for every Ecto repo

      With an Ecto repo, it also sends how long queries waited for a pool
      connection each second, and times each query by its SQL, without its
      parameters. With a Postgres repo, it reads Postgres's own commits,
      writes, reads, WAL and waits, and its main settings, over a connection
      of its own, and Postgres's own time and rows for each query when the
      `pg_stat_statements` extension is there. A `:find_limit` verdict then
      says when the pool or the database was the limit, and what to change.

      It also says what the schedulers spent their time on every second,
      such as running code, garbage collecting or spinning, and which kinds
      of process did the work, every five seconds.

    * `:profile` - with `:probe`, samples where the application's busiest
      processes are for a few seconds, to tell which functions and lines the
      work went to. With `:find_limit`, it profiles the end of each step's
      hold without being asked, leaves those seconds out of the step's
      thresholds, as profiling costs the application some CPU, and its
      verdict names the function the work went to at the step that failed.
      Takes `true`, which profiles halfway through other runs, `false`, or a
      keyword list of:
      * `:at` - when to profile instead, as a list of times into the run
      * `:for` - how long each profile lasts, 5 seconds by default

    * `:chaos` - breaks something in the application on purpose during the
      run, such as killing a process or a node, or splitting two nodes, and
      says what the users saw: dropped connections, errors, how long they took
      to join again, messages lost or missed, and how long until the app was
      back to how it was. Takes a list of actions, each a keyword list with
      `:at` and one of `:kill`, `:kill_kind`, `:suspend`, `:split`,
      `:kill_node`, `:stop_node` or `:run`. Actions given in a scenario's
      `options/0` are only taken with `chaos: true`, or `--chaos`. They need
      `:probe` on the nodes they act on. See the "Breaking things on purpose"
      guide.

    * `:repeat` - runs the scenario this many times after a warm-up, and
      returns one result with the median of each number, and each timing's
      range over the runs as `:spread`. Not with `:find_limit` or `:chaos`.

    * `:baseline` - a result to check this one against, or the path of a file
      written with `mix stampede.run --out`. Each timing's p95 may get
      `:regression` percent slower, 20 by default, and thresholds can be
      relative to it, such as `{"channel.join", p95: "+15%"}`. A timing only
      fails when every run of a `:repeat` was over its limit. The result's
      `:baseline` has the checks, and it doesn't pass when one failed.

    * `:progress` - prints the number of VUs, iterations and errors every
      second. Defaults to `false`.

  Durations are milliseconds or anything else `Kernel.to_timeout/1` accepts,
  such as `[second: 30]` or `Duration.new!(minute: 1)`.
  """
  @spec run(module(), keyword()) :: Stampede.Result.t()
  defdelegate run(scenario, opts \\ []), to: Stampede.Runner

  @doc """
  Runs several scenarios at the same time, and returns their results in the
  same order.

  Real traffic mixes kinds of users, such as many people reading a page while
  a few post to it. Each scenario runs with its own options, thresholds and
  setup, as with `run/2`, so each kind of user can have its own number of
  VUs or rate:

      [reading, posting] = Stampede.run_parallel([MyApp.Load.Reading, MyApp.Load.Posting])

  `opts` apply to every scenario and take precedence over their own options.
  Every scenario's options are checked, and its `c:Stampede.Scenario.setup/1`
  called, before any VU starts. With `progress: true`, each progress line
  names its scenario.
  """
  @spec run_parallel([module()], keyword()) :: [Stampede.Result.t()]
  defdelegate run_parallel(scenarios, opts \\ []), to: Stampede.Runner

  @doc """
  Calls `fun` and records how long it took as the timing `name`.

  Returns what `fun` returns. Nothing is recorded if `fun` raises, or when it
  is called outside of a run.

      Stampede.measure("checkout", fn -> MyApp.Client.checkout(cart) end)
  """
  @spec measure(String.t(), (-> result)) :: result when result: var
  def measure(name, fun) when is_binary(name) and is_function(fun, 0) do
    started_at = System.monotonic_time()
    result = fun.()
    Metrics.record_since(Metrics.current(), name, started_at)
    result
  end

  @doc """
  Records `duration`, given in `unit`, as the timing `name`.

  Useful when the duration comes from somewhere else, such as a timestamp
  sent back by the server.
  """
  @spec record(String.t(), non_neg_integer(), System.time_unit()) :: :ok
  def record(name, duration, unit \\ :millisecond)
      when is_binary(name) and is_integer(duration) and duration >= 0 do
    Metrics.record(Metrics.current(), name, System.convert_time_unit(duration, unit, :native))
  end

  @doc """
  Adds `amount` to the counter `name`.
  """
  @spec increment(String.t(), pos_integer()) :: :ok
  def increment(name, amount \\ 1) when is_binary(name) and is_integer(amount) and amount > 0 do
    Metrics.increment(Metrics.current(), name, amount)
  end

  @doc """
  Records whether `condition` holds as the check `name`, and returns it as a
  boolean.

  Unlike a failed match, a failed check does not end the iteration. The
  summary shows how often each check passed, and thresholds can limit how
  many fail:

      Stampede.check("status is 200", response.status == 200)

      thresholds: [{"status is 200", failed_rate: 0.01}]
  """
  @spec check(String.t(), as_boolean(term())) :: boolean()
  def check(name, condition) when is_binary(name) do
    passed? = !!condition
    Metrics.check(Metrics.current(), name, passed?)
    passed?
  end
end
