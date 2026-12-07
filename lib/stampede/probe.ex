defmodule Stampede.Probe do
  @moduledoc false

  # Watches the application under test from the inside during a run. An agent
  # runs on each of the application's nodes for as long as the run does, and
  # sends how busy the node is every second. What it times with telemetry
  # comes back at the end, as `server.*` metrics. The application needs no
  # changes: its node is reached over Erlang distribution, and the agent's
  # code is loaded there and removed afterwards.

  alias Stampede.Metrics
  alias Stampede.Probe.{Agent, Chaos, Crowd, Profiler, Queries, Work}

  @modules [Agent, Chaos, Crowd, Metrics, Profiler, Queries, Work]
  # Long enough for a profile that was under way to finish.
  @stop_timeout 12_000

  # Starts an agent on each of `nodes`, sending to the calling process.
  # The modules loaded on the app's nodes, compiled by the Elixir the load
  # test runs on, which may be newer than the app's.
  def modules, do: @modules

  def start(nil), do: %{}

  def start(nodes) do
    nodes
    |> List.wrap()
    |> Enum.uniq()
    |> Map.new(fn node ->
      connect!(node)
      loaded = load(node)
      {:ok, pid} = call(node, Agent, :start, [self()])
      {pid, %{node: node, monitor: Process.monitor(pid), loaded: loaded}}
    end)
  end

  # Readies `node` to run Stampede's code there, as for the agent, for
  # something else, and returns what `release/1` undoes.
  def prepare(node) do
    connect!(node)
    %{node: node, loaded: load(node)}
  end

  def release(prepared), do: unload(prepared)

  # Stops the agents and returns, for each, the rows of what they timed, the
  # rows of the queries they timed, and any profile that was under way. An
  # app that crashed during the run can't answer, so `latest` has the last
  # rows each agent sent.
  def stop(probes, latest \\ %{}) do
    for {pid, probe} <- probes do
      send(pid, :stop)
      latest = Map.get(latest, pid, %{rows: [], queries: []})
      done = await_done(pid, probe.monitor, latest, %{profiles: [], marks: [], statements: []})
      unload(probe)
      done
    end
  end

  # What came in after the run stopped listening is kept too: a profile under
  # way, and what the last step of a --find-limit run did to the queries.
  defp await_done(pid, monitor, latest, late) do
    receive do
      {:probe_rows, ^pid, rows} ->
        await_done(pid, monitor, rows, late)

      {:probe_profile, ^pid, ref, profile} ->
        await_done(pid, monitor, latest, %{late | profiles: [{ref, profile} | late.profiles]})

      {:probe_mark, ^pid, index, data} ->
        await_done(pid, monitor, latest, %{late | marks: [{index, data} | late.marks]})

      {:probe_statements, ^pid, index, statements} ->
        late = %{late | statements: [{index, statements} | late.statements]}
        await_done(pid, monitor, latest, late)

      {:probe_done, ^pid, rows} ->
        Process.demonitor(monitor, [:flush])
        flush(pid)
        Map.merge(rows, late)

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        flush(pid)
        Map.merge(latest, late)
    after
      @stop_timeout ->
        Process.demonitor(monitor, [:flush])
        flush(pid)
        Map.merge(latest, late)
    end
  end

  # What an agent sent while it stopped, which the run no longer needs.
  defp flush(pid) do
    receive do
      {tag, ^pid, _} when tag in [:probe, :probe_queues, :probe_work] -> flush(pid)
    after
      0 -> :ok
    end
  end

  # A second of a run with several probes: adds up what can be added, and
  # keeps the busiest node's load.
  def merge_samples(samples) do
    # What the schedulers did is the nodes' average.
    schedulers = for %{schedulers: %{} = shares} <- samples, do: shares

    samples
    |> Enum.map(&Map.delete(&1, :schedulers))
    |> merge_numbers()
    |> then(fn
      merged when schedulers == [] ->
        merged

      merged ->
        average =
          schedulers
          |> Enum.reduce(%{}, &Map.merge(&2, &1, fn _state, a, b -> a + b end))
          |> Map.new(fn {state, sum} -> {state, sum / length(schedulers)} end)

        Map.put(merged, :schedulers, average)
    end)
  end

  defp merge_numbers(samples) do
    Enum.reduce(samples, fn sample, merged ->
      Map.merge(merged, sample, fn
        :busy, a, b ->
          max(a, b)

        # Each node sees the same database, but only one may have sent its
        # settings that second.
        :database, a, b ->
          Map.merge(Map.take(b, [:settings]), a)

        :pool, a, b ->
          %{
            size: a.size + b.size,
            queries: a.queries + b.queries,
            wait_ms: max(a.wait_ms, b.wait_ms)
          }

        _key, a, b ->
          a + b
      end)
    end)
  end

  # What the agents saw over a whole run, at its peak.
  def summary(probes, timeline, queues, lost \\ [])

  def summary(probes, _timeline, _queues, _lost) when map_size(probes) == 0, do: nil

  def summary(probes, timeline, queues, lost) do
    samples = for %{server: server} <- timeline, do: server

    %{
      nodes: probes |> Map.values() |> Enum.map(&Atom.to_string(&1.node)) |> Enum.sort(),
      lost: lost |> Enum.map(&Atom.to_string(probes[&1].node)) |> Enum.sort(),
      busy: peak(samples, :busy),
      memory: peak(samples, :memory),
      processes: peak(samples, :processes),
      run_queue: peak(samples, :run_queue),
      queues: queues |> Enum.sort_by(&(-&1.length)) |> Enum.take(5),
      database: database_peak(samples),
      pool: pool_peak(samples)
    }
  end

  defp peak(samples, key), do: samples |> Enum.map(& &1[key]) |> Enum.max(fn -> 0 end)

  defp database_peak(samples) do
    case for %{database: database} <- samples, do: database do
      [] ->
        nil

      databases ->
        peaks =
          Map.new([:commits, :writes, :reads, :connections, :active], &{&1, peak(databases, &1)})

        wal =
          case for %{wal: wal} when is_number(wal) <- databases, do: wal do
            [] -> nil
            wals -> Enum.max(wals)
          end

        Map.merge(peaks, %{wal: wal, settings: Enum.find_value(databases, & &1[:settings])})
    end
  end

  defp pool_peak(samples) do
    case for %{pool: pool} <- samples, do: pool do
      [] -> nil
      pools -> %{size: peak(pools, :size), wait_ms: peak(pools, :wait_ms)}
    end
  end

  defp connect!(node) when node == node(), do: :ok

  defp connect!(node) do
    if not Node.alive?() do
      raise ArgumentError,
            "expected this node to be named to reach #{node}, such as with: " <>
              "elixir --name loader@127.0.0.1 --cookie <the app's cookie> -S mix stampede.run ..."
    end

    if not hidden_connect(node) do
      raise ArgumentError,
            "could not connect to #{node} to probe it, check that it's running, " <>
              "and that this node has the same cookie"
    end
  end

  # A hidden connection keeps this node out of the app's cluster: the app's
  # :global, and libraries that follow which nodes are up, don't count it.
  defp hidden_connect(node) do
    if function_exported?(:net_kernel, :hidden_connect_node, 1),
      do: :net_kernel.hidden_connect_node(node),
      else: Node.connect(node)
  end

  # Returns the modules it had to load: those the node lacks, and those it
  # has from another version of Stampede, along with that version's code, to
  # put back after.
  defp load(node) when node == node(), do: []

  defp load(node) do
    for module <- @modules,
        theirs = loaded(node, module),
        theirs != :same do
      {^module, binary, file} = :code.get_object_code(module)
      {:module, ^module} = call(node, :code, :load_binary, [module, file, binary])
      {module, theirs}
    end
  end

  defp loaded(node, module) do
    cond do
      not call(node, Code, :ensure_loaded?, [module]) ->
        :none

      call(node, module, :module_info, [:md5]) == module.module_info(:md5) ->
        :same

      true ->
        case call(node, :code, :get_object_code, [module]) do
          {^module, binary, file} -> {binary, file}
          :error -> :none
        end
    end
  end

  defp unload(%{node: node, loaded: loaded}) do
    for {module, theirs} <- loaded do
      case theirs do
        :none ->
          call(node, :code, :delete, [module])

        {binary, file} ->
          call(node, :code, :load_binary, [module, file, binary])
      end

      call(node, :code, :soft_purge, [module])
    end
  catch
    # The node went away, and the code went with it.
    :error, {:erpc, _reason} -> :ok
  end

  defp call(node, module, function, args) when node == node() do
    apply(module, function, args)
  end

  defp call(node, module, function, args), do: :erpc.call(node, module, function, args)
end

defmodule Stampede.Probe.Agent do
  @moduledoc false

  # Runs on the application's node, so it can't rely on anything but Elixir,
  # Stampede.Metrics and, if the application has them, telemetry and Postgrex.
  # It stops by itself if the run goes away.
  #
  # When the app has an Ecto repo, it also sends how long queries waited for a
  # connection from the pool each second. When that repo uses Postgres, it
  # opens one connection of its own with the repo's settings, outside the
  # app's pool, and sends Postgres's own numbers every second too.

  alias Stampede.Metrics
  alias Stampede.Probe.{Profiler, Queries, Work}

  @interval 1_000
  @backtrace_depth 40
  # Every this many seconds, it looks at the processes, see Stampede.Probe.Work.
  @scan_every 5
  @rows_every 10

  @timings %{
    [:phoenix, :endpoint, :stop] => "server.http",
    [:phoenix, :channel_joined] => "server.channel.join",
    [:phoenix, :channel_handled_in] => "server.channel.event",
    [:phoenix, :live_view, :mount, :stop] => "server.live.mount",
    [:phoenix, :live_view, :handle_event, :stop] => "server.live.event"
  }

  # Returns once the agent's telemetry handlers are attached, so that the
  # run's first VUs don't come before them and go uncounted on the server.
  def start(controller) do
    starter = self()
    pid = spawn(fn -> init(controller, starter) end)
    monitor = Process.monitor(pid)

    receive do
      {:attached, ^pid} ->
        Process.demonitor(monitor, [:flush])
        {:ok, pid}

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, reason}
    after
      10_000 ->
        Process.demonitor(monitor, [:flush])
        {:ok, pid}
    end
  end

  defp init(controller, starter) do
    Process.put(:"$initial_call", {Stampede.Probe, :agent, 0})
    monitor = Process.monitor(controller)
    Process.flag(:priority, :high)
    :erlang.system_flag(:scheduler_wall_time, true)
    {schedulers_on?, schedulers} = Work.schedulers_start()
    # Stacks are only as deep as this, which is 8 by default, and an app's
    # own functions are often further from where the work happens.
    backtrace_depth = :erlang.system_flag(:backtrace_depth, @backtrace_depth)
    table = Metrics.new()
    queries = Queries.new()
    pool = :ets.new(__MODULE__, [:public, :set, write_concurrency: true])
    repos = repos()
    attach(table, queries, pool, repos)
    send(starter, {:attached, self()})
    database = start_database(repos)
    Process.send_after(self(), :sample, @interval)

    %{
      controller: controller,
      monitor: monitor,
      table: table,
      queries: queries,
      marked: %{},
      requests: 0,
      scheduler_time: scheduler_time(),
      schedulers: schedulers,
      schedulers_on?: schedulers_on?,
      backtrace_depth: backtrace_depth,
      ticks: 0,
      pool: pool,
      pool_size: pool_size(repos),
      pool_last: {0, 0},
      database: nil,
      database_pid: database,
      work: nil,
      scanning?: false,
      busiest: [],
      clogged: [],
      profiling: %{}
    }
    |> start_scan()
    |> loop()
  end

  defp loop(%{monitor: monitor} = state) do
    receive do
      :sample ->
        Process.send_after(self(), :sample, @interval)
        state |> sample() |> scan() |> loop()

      {:scanned, work, queues, busiest, scan} ->
        if work, do: send(state.controller, {:probe_work, self(), work})

        if queues != [] do
          send(state.controller, {:probe_queues, self(), Enum.map(queues, &Map.delete(&1, :pid))})
        end

        clogged = Enum.map(queues, &{&1.pid, &1.process})
        loop(%{state | work: scan, scanning?: false, busiest: busiest, clogged: clogged})

      {:database, database} ->
        # A newer reading replaces one not sent yet, but not the settings it had.
        database =
          case state.database do
            %{settings: settings} -> Map.put_new(database, :settings, settings)
            _none -> database
          end

        loop(%{state | database: database})

      {:mark, index} ->
        if state.database_pid, do: send(state.database_pid, {:statements, :mark, index})
        loop(mark(state, index))

      {:statements, index, statements} when is_integer(index) ->
        send(state.controller, {:probe_statements, self(), index, statements})
        loop(state)

      {:profile, ref, duration} ->
        loop(profile(state, ref, duration))

      {:profiled, ref, profile} ->
        send(state.controller, {:probe_profile, self(), ref, profile})
        loop(%{state | profiling: Map.delete(state.profiling, ref)})

      :stop ->
        finish(state)
        await_profiles(state)
        rows = Map.put(rows(state), :run_statements, statements(state))
        send(state.controller, {:probe_done, self(), rows})

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        finish(state)
    end
  end

  defp finish(state) do
    detach()
    Work.schedulers_stop(state.schedulers_on?)

    # Another run may have raised it, and is the one to put it back.
    if state.backtrace_depth != @backtrace_depth,
      do: :erlang.system_flag(:backtrace_depth, state.backtrace_depth)
  end

  # A profile under way when the run ends is often of the step that failed,
  # which is the one most worth having.
  defp await_profiles(%{profiling: profiling}) when map_size(profiling) == 0, do: :ok

  defp await_profiles(state) do
    receive do
      {:profiled, ref, profile} ->
        send(state.controller, {:probe_profile, self(), ref, profile})
        await_profiles(%{state | profiling: Map.delete(state.profiling, ref)})
    after
      10_000 -> :ok
    end
  end

  # Every query is timed once, by its SQL, and they add up to
  # "server.ecto.query" here.
  defp rows(state) do
    queries = query_rows(state.queries)

    all =
      for {{:timing, _id, bucket}, count} <- queries, reduce: %{} do
        acc -> Map.update(acc, {:timing, "server.ecto.query", bucket}, count, &(&1 + count))
      end

    sum = Enum.sum(for {{:sum, _id}, sum} <- queries, do: sum)
    all = if all == %{}, do: [], else: [{{:sum, "server.ecto.query"}, sum} | Map.to_list(all)]

    %{rows: Metrics.rows(state.table) ++ all, queries: queries}
  end

  # What Postgres counted for each statement over the whole run.
  defp statements(%{database_pid: nil}), do: []

  defp statements(state) do
    send(state.database_pid, {:statements, :stop, nil})
    await_statements(state)
  end

  # A step's statements may come first, and are sent on.
  defp await_statements(state) do
    receive do
      {:statements, :run, statements} ->
        statements

      {:statements, index, statements} ->
        send(state.controller, {:probe_statements, self(), index, statements})
        await_statements(state)
    after
      2_000 -> []
    end
  end

  # Only what a summary of the queries needs.
  defp query_rows(queries) do
    for {key, _value} = row <- Metrics.rows(queries),
        match?({:timing, _, _}, key) or match?({:sum, _}, key) or match?({:text, _}, key) or
          match?({:caller, _, _}, key),
        do: row
  end

  # The queries since the last mark, for a step of a --find-limit run.
  defp mark(state, index) do
    rows = query_rows(state.queries)
    counts = for {key, value} <- rows, is_integer(value), into: %{}, do: {key, value}
    delta = Metrics.delta(counts, state.marked)
    texts = for {{:text, _id}, _text} = row <- rows, do: row
    requests = requests(Metrics.rows(state.table))

    send(
      state.controller,
      {:probe_mark, self(), index,
       %{queries: Map.to_list(delta) ++ texts, requests: requests - state.requests}}
    )

    %{state | marked: counts, requests: requests}
  end

  # Profiles the busiest processes of the last look, and those with the
  # longest queues, as one that can't keep up is always busy. Before the
  # first look, the profiler finds them itself.
  defp profile(state, ref, duration) do
    targets =
      case Enum.uniq_by(state.clogged ++ state.busiest, &elem(&1, 0)) do
        [] -> :busiest
        targets -> targets
      end

    Profiler.start(targets, duration, self(), ref)
    %{state | profiling: Map.put(state.profiling, ref, true)}
  end

  defp sample(state) do
    scheduler_time = scheduler_time()
    memory = :erlang.memory()
    {schedulers, counters} = Work.schedulers(state.schedulers)

    {pool, pool_last} = pool_sample(state)

    sample =
      %{
        busy: busy(state.scheduler_time, scheduler_time),
        memory: memory[:total],
        processes: :erlang.system_info(:process_count),
        run_queue: :erlang.statistics(:total_run_queue_lengths)
      }
      |> put_some(:schedulers, schedulers)
      |> put_some(:pool, pool)
      |> put_some(:database, state.database)

    send(state.controller, {:probe, self(), sample})

    %{
      state
      | scheduler_time: scheduler_time,
        schedulers: counters,
        ticks: state.ticks + 1,
        pool_last: pool_last,
        database: nil
    }
  end

  # What the app was asked to do, to say how many queries each took.
  defp requests(rows) do
    Enum.sum(
      for name <- ~w(server.http server.channel.event server.live.event),
          do: Metrics.count(rows, name)
    )
  end

  defp put_some(map, _key, nil), do: map
  defp put_some(map, key, value), do: Map.put(map, key, value)

  # The queries since the last second, and how long they waited on average for
  # a connection from the pool.
  defp pool_sample(%{pool_size: nil} = state), do: {nil, state.pool_last}

  defp pool_sample(state) do
    {sum, count} =
      state.pool
      |> :ets.tab2list()
      |> Enum.reduce({0, 0}, fn {_key, sum, count}, {sums, counts} ->
        {sums + sum, counts + count}
      end)

    {last_sum, last_count} = state.pool_last
    queries = count - last_count
    wait_ms = if queries > 0, do: (sum - last_sum) / queries / 1000, else: 0.0
    {%{size: state.pool_size, queries: queries, wait_ms: wait_ms}, {sum, count}}
  end

  defp scan(%{ticks: ticks} = state) do
    if rem(ticks, @rows_every) == 1,
      do: send(state.controller, {:probe_rows, self(), rows(state)})

    if rem(ticks, @scan_every) == 1, do: start_scan(state), else: state
  end

  # A look at the processes runs apart from the agent, which keeps sending
  # every second meanwhile. The first one is only to measure from.
  defp start_scan(%{scanning?: true} = state), do: state

  defp start_scan(state) do
    agent = self()
    scan = state.work

    spawn(fn ->
      Process.put(:"$initial_call", {Stampede.Probe, :scan, 0})
      {work, queues, busiest, scan} = Work.scan(scan || Work.new())
      send(agent, {:scanned, work, queues, busiest, scan})
    end)

    %{state | scanning?: true}
  end

  defp scheduler_time do
    count = :erlang.system_info(:schedulers)

    :erlang.statistics(:scheduler_wall_time)
    |> Enum.filter(fn {id, _active, _total} -> id <= count end)
    |> Enum.sort()
  end

  defp busy(before, now) do
    {active, total} =
      Enum.zip_reduce(before, now, {0, 0}, fn {_, active1, total1},
                                              {_, active2, total2},
                                              {a, t} ->
        {a + active2 - active1, t + total2 - total1}
      end)

    if total > 0, do: active / total, else: 0.0
  end

  defp attach(table, queries, pool, repos) do
    if telemetry?() do
      events = Map.merge(@timings, Map.new(repos, &{query_event(&1), :ecto}))

      :telemetry.attach_many(handler(), Map.keys(events), &__MODULE__.handle_event/4, %{
        table: table,
        queries: queries,
        own: Work.own_apps(),
        pool: pool,
        events: events
      })
    end
  end

  defp repos do
    for {app, _description, _version} <- Application.loaded_applications(),
        repo <- Application.get_env(app, :ecto_repos, []),
        uniq: true,
        do: repo
  end

  defp repo_config(repo) do
    repo.config()
  rescue
    _not_started -> []
  end

  defp pool_size([]), do: nil
  defp pool_size(repos), do: repos |> Enum.map(&(repo_config(&1)[:pool_size] || 10)) |> Enum.sum()

  defp detach do
    if telemetry?(), do: :telemetry.detach(handler())
  end

  # Telemetry may be on the code path without having been started.
  defp telemetry? do
    Code.ensure_loaded?(:telemetry) and Process.whereis(:telemetry_handler_table) != nil
  end

  defp handler, do: {__MODULE__, self()}

  defp query_event(repo) do
    case repo.config()[:telemetry_prefix] do
      nil -> default_prefix(repo)
      prefix -> prefix
    end
    |> Kernel.++([:query])
  rescue
    _not_started -> default_prefix(repo) ++ [:query]
  end

  defp default_prefix(repo) do
    repo |> Module.split() |> Enum.map(&String.to_atom(Macro.underscore(&1)))
  end

  @doc false
  def handle_event(event, measurements, metadata, %{table: table, events: events} = config) do
    case events[event] do
      :ecto ->
        Queries.record(config.queries, metadata[:query], measurements[:total_time], config.own)
        record(table, "server.ecto.queue", measurements[:queue_time])
        count_wait(config.pool, measurements[:queue_time])

      name ->
        record(table, name, measurements[:duration])
    end
  end

  defp record(table, name, duration) when is_integer(duration) and duration >= 0 do
    Metrics.record_quietly(table, name, duration)
  end

  defp record(_table, _name, _duration), do: :ok

  defp count_wait(pool, queue_time) do
    waited =
      if is_integer(queue_time),
        do: System.convert_time_unit(queue_time, :native, :microsecond),
        else: 0

    # A row per scheduler, as every query in the app comes through here.
    key = {:wait, :erlang.system_info(:scheduler_id)}
    :ets.update_counter(pool, key, [{2, waited}, {3, 1}], {key, 0, 0})
  end

  @database_keys [
    :hostname,
    :port,
    :username,
    :password,
    :database,
    :ssl,
    :ssl_opts,
    :socket,
    :socket_dir,
    :socket_options,
    :parameters,
    :connect_timeout
  ]

  # Every commit, row and wait, for the database the app is using, from
  # Postgres's own statistics.
  @database_stats """
  select xact_commit, tup_inserted + tup_updated + tup_deleted, tup_fetched, blks_read, blks_hit, numbackends
  from pg_stat_database where datname = current_database()
  """

  @database_waits """
  select coalesce(wait_event_type || ':' || wait_event, 'running'), count(*)::int
  from pg_stat_activity
  where datname = current_database() and state = 'active' and pid <> pg_backend_pid()
  group by 1
  """

  # Postgres 14 and newer.
  @database_wal "select wal_bytes::bigint from pg_stat_wal"

  # Read once. `setting = boot_val` rather than `source = 'default'`, since
  # initdb writes some defaults, such as shared_buffers, into the config file.
  @database_settings """
  select name, current_setting(name), setting = boot_val
  from pg_settings where name = any($1)
  """

  @settings ~w(shared_buffers effective_cache_size work_mem random_page_cost max_wal_size
               max_connections synchronous_commit)

  defp start_database(repos) do
    with repo when repo != nil <- Enum.find(repos, &postgres?/1) do
      opts = repo |> repo_config() |> Keyword.take(@database_keys) |> Keyword.put(:pool_size, 1)
      agent = self()

      spawn(fn ->
        Process.put(:"$initial_call", {Stampede.Probe, :database, 0})
        database_init(agent, opts)
      end)
    end
  end

  defp postgres?(repo) do
    Code.ensure_loaded?(Postgrex) and Code.ensure_loaded?(repo) and
      function_exported?(repo, :__adapter__, 0) and repo.__adapter__() == Ecto.Adapters.Postgres
  end

  defp database_init(agent, opts) do
    monitor = Process.monitor(agent)
    Process.flag(:trap_exit, true)

    case apply(Postgrex, :start_link, [opts]) do
      {:ok, conn} ->
        # The first reading is only a baseline, so it's taken right away.
        send(self(), :sample)

        statements = database_statements(conn)

        database_loop(%{
          agent: agent,
          monitor: monitor,
          conn: conn,
          last: nil,
          settings: database_settings(conn),
          statements_start: statements,
          statements_last: statements
        })

      _error ->
        :ok
    end
  end

  defp database_loop(%{monitor: monitor, conn: conn} = state) do
    receive do
      :sample ->
        Process.send_after(self(), :sample, @interval)
        state |> database_sample() |> database_loop()

      {:statements, why, index} ->
        state |> statements_since(why, index) |> database_loop()

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        Process.exit(conn, :shutdown)

      {:EXIT, ^conn, _reason} ->
        :ok
    end
  end

  # Postgres's own count, time and rows of each statement run on the app's
  # database, from pg_stat_statements, when it's there. Postgres 13 renamed
  # the time.
  @statements """
  select query, calls, total_exec_time, rows from pg_stat_statements
  where dbid = (select oid from pg_database where datname = current_database())
  """

  @statements_12 """
  select query, calls, total_time, rows from pg_stat_statements
  where dbid = (select oid from pg_database where datname = current_database())
  """

  defp database_statements(conn) do
    with {:error, _} <- database_query(conn, @statements, [], 5_000),
         {:error, _} <- database_query(conn, @statements_12, [], 5_000) do
      nil
    else
      {:ok, %{rows: rows}} ->
        Enum.reduce(rows, %{}, fn [query, calls, time, count], acc ->
          text = if is_binary(query), do: Queries.normalize(query), else: "?"

          Map.update(acc, text, {calls, time, count}, fn {c, t, r} ->
            {c + calls, t + time, r + count}
          end)
        end)
    end
  end

  # What Postgres counted since the last step for a mark, or since the run
  # started when it's over.
  defp statements_since(%{statements_start: nil} = state, why, index) do
    reply(state, why, index, [])
    state
  end

  defp statements_since(state, why, index) do
    case database_statements(state.conn) do
      nil ->
        reply(state, why, index, [])
        state

      now ->
        since = if why == :mark, do: state.statements_last, else: state.statements_start
        reply(state, why, index, statements_delta(now, since))
        %{state | statements_last: now}
    end
  end

  defp reply(state, :mark, index, statements),
    do: send(state.agent, {:statements, index, statements})

  defp reply(state, :stop, _index, statements),
    do: send(state.agent, {:statements, :run, statements})

  defp statements_delta(now, before) do
    for {query, {calls, time, rows}} <- now,
        {calls0, time0, rows0} = Map.get(before, query, {0, 0.0, 0}),
        calls > calls0 do
      %{query: query, calls: calls - calls0, time: time - time0, rows: rows - rows0}
    end
  end

  defp database_sample(state) do
    with {:ok, %{rows: [[commits, writes, reads, blocks_read, blocks_hit, backends]]}} <-
           database_query(state.conn, @database_stats),
         {:ok, %{rows: waits}} <- database_query(state.conn, @database_waits) do
      wal =
        case database_query(state.conn, @database_wal) do
          {:ok, %{rows: [[wal]]}} -> wal
          _older_postgres -> nil
        end

      counters =
        {System.monotonic_time(:millisecond), commits, writes, reads, blocks_read, blocks_hit,
         wal}

      if state.last do
        rates = database_rates(state.last, counters, backends, waits)
        # The settings don't change during a run, so only the first second has them.
        rates = if state.settings, do: Map.put(rates, :settings, state.settings), else: rates
        send(state.agent, {:database, rates})
        %{state | last: counters, settings: nil}
      else
        %{state | last: counters}
      end
    else
      _error -> state
    end
  end

  defp database_query(conn, sql, params \\ [], timeout \\ 900) do
    apply(Postgrex, :query, [conn, sql, params, [timeout: timeout]])
  catch
    :exit, _reason -> {:error, :timeout}
  end

  defp database_settings(conn) do
    case database_query(conn, @database_settings, [@settings]) do
      {:ok, %{rows: rows}} ->
        Map.new(rows, fn [name, value, default] -> {name, %{value: value, default: default}} end)

      _error ->
        nil
    end
  end

  defp database_rates(before, now, backends, waits) do
    {t0, commits0, writes0, reads0, read0, hit0, wal0} = before
    {t1, commits1, writes1, reads1, read1, hit1, wal1} = now
    seconds = max(t1 - t0, 1) / 1000
    blocks = read1 - read0 + (hit1 - hit0)

    %{
      commits: (commits1 - commits0) / seconds,
      writes: (writes1 - writes0) / seconds,
      reads: (reads1 - reads0) / seconds,
      cache_hit: if(blocks > 0, do: (hit1 - hit0) / blocks),
      wal: if(wal0 && wal1, do: (wal1 - wal0) / seconds),
      # Not counting the probe's own connection.
      connections: max(backends - 1, 0),
      active: waits |> Enum.map(fn [_wait, count] -> count end) |> Enum.sum(),
      waits: Map.new(waits, fn [wait, count] -> {wait, count} end)
    }
  end
end
