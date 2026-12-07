defmodule Stampede.ProbeTest do
  # What the agent times is everything on this node, and the Ecto test changes
  # the application's environment, so no other test may run alongside.
  use ExUnit.Case, async: false

  alias Stampede.Test.{Lobby, Observed}

  test "reports how the app's node is doing, every second and at its peak" do
    result = Stampede.run(Observed, vus: 1, duration: 2_500, probe: node())

    assert %{nodes: [name], busy: busy, memory: memory, processes: processes} = result.server
    assert name == Atom.to_string(node())
    assert busy >= 0 and busy <= 1
    assert memory > 0
    assert processes > 0
    assert result.server.run_queue >= 0
    assert result.server.queues == []

    assert [%{server: %{busy: _, memory: _, processes: _, run_queue: _}} | _] =
             Enum.filter(result.timeline, &Map.has_key?(&1, :server))
  end

  # The probe's modules are compiled by the load test's Elixir and run on the
  # app's, which can be older. Elixir 1.20 compiles `x in list` into a call to
  # Enum.__in__/2, which 1.19 doesn't have, so the profiler broke on a 1.19
  # app. Helpers like that belong to the compiler of one version, and the only
  # Stampede code the modules may call is their own.
  test "the code loaded on the app calls no compiler helpers, and only itself of Stampede" do
    shipped = Stampede.Probe.modules()

    calls =
      for module <- shipped,
          {^module, binary, _file} = :code.get_object_code(module),
          {:ok, {_, [imports: imports]}} = :beam_lib.chunks(binary, [:imports]),
          {called, function, arity} <- imports,
          String.starts_with?(Atom.to_string(called), "Elixir."),
          uniq: true,
          do: {called, function, arity}

    assert calls != []

    helpers =
      Enum.filter(calls, fn {_, function, _} -> String.starts_with?("#{function}", "__") end)

    assert helpers == []

    stampede =
      Enum.filter(calls, fn {called, _, _} ->
        String.starts_with?("#{called}", "Elixir.Stampede.")
      end)

    assert stampede -- Enum.filter(stampede, fn {called, _, _} -> called in shipped end) == []
  end

  test "samples the processes of an app too big to scan whole" do
    parent = self()
    extra = 20_001 - :erlang.system_info(:process_count)

    pids =
      for _ <- 1..max(extra, 1) do
        spawn(fn -> receive(do: (:stop -> send(parent, :stopped))) end)
      end

    try do
      first = Stampede.Probe.Work.scan(Stampede.Probe.Work.new())
      Process.sleep(50)
      {work, _queues, busiest, _state} = Stampede.Probe.Work.scan(elem(first, 3))

      assert [_ | _] = work.kinds
      assert is_list(busiest)
    after
      Enum.each(pids, &send(&1, :stop))
    end
  end

  test "has no :server without a probe" do
    result = Stampede.run(Observed, vus: 1, duration: 100)

    assert result.server == nil
    refute Enum.any?(result.timeline, &Map.has_key?(&1, :server))
  end

  test "times what the app does, as server metrics that merge with the rest" do
    result = Stampede.run(Lobby, vus: 2, duration: 1_500, graceful_stop: 10_000, probe: node())

    assert result.metrics["server.channel.join"].count >= 2
    assert result.metrics["server.channel.event"].count >= 2
    # A ping can take under a microsecond, which rounds down to 0, but a join can't.
    assert result.metrics["server.channel.join"].p95 > 0
    assert result.metrics["channel.push"].count > 0
  end

  test "takes thresholds on what the app timed" do
    thresholds = [{"server.channel.event", p95: 60_000}, {"server.channel.join", count: 0}]

    result =
      Stampede.run(Lobby, vus: 1, duration: 1_500, probe: node(), thresholds: thresholds)

    assert [%{passed?: true}, %{metric: "server.channel.join", passed?: false}] =
             result.thresholds
  end

  defmodule Repo do
    def config, do: [telemetry_prefix: [:my, :repo]]
  end

  defmodule Querying do
    use Stampede.Scenario

    @impl true
    def run(_vu) do
      native = System.convert_time_unit(5, :millisecond, :native)
      :telemetry.execute([:my, :repo, :query], %{total_time: native, queue_time: native}, %{})
      Process.sleep(50)
    end
  end

  test "finds the app's Ecto repos and times their queries" do
    Application.put_env(:stampede, :ecto_repos, [Repo])
    on_exit(fn -> Application.delete_env(:stampede, :ecto_repos) end)

    result = Stampede.run(Querying, vus: 1, duration: 500, probe: node())

    assert result.metrics["server.ecto.query"].p50 >= 4
    assert result.metrics["server.ecto.queue"].p50 >= 4
  end

  test "shows how long queries waited for a connection from the pool, every second" do
    Application.put_env(:stampede, :ecto_repos, [Repo])
    on_exit(fn -> Application.delete_env(:stampede, :ecto_repos) end)

    result = Stampede.run(Querying, vus: 1, duration: 2_500, probe: node())

    assert [%{size: 10, wait_ms: wait} | _] =
             for(%{server: %{pool: pool}} <- result.timeline, pool.queries > 0, do: pool)

    assert wait >= 4
    assert %{size: 10, wait_ms: peak} = result.server.pool
    assert peak >= 4
  end

  defmodule PostgresRepo do
    def __adapter__, do: Ecto.Adapters.Postgres

    def config do
      Stampede.TestPostgres.opts() ++ [telemetry_prefix: [:test, :postgres_repo], pool_size: 3]
    end
  end

  defmodule Writing do
    use Stampede.Scenario

    @impl true
    def setup(_opts) do
      {:ok, conn} = Postgrex.start_link(Stampede.TestPostgres.opts())

      Postgrex.query!(
        conn,
        "create table if not exists stampede_probe_test (id bigserial primary key)",
        []
      )

      conn
    end

    @impl true
    def run(vu) do
      Postgrex.query!(vu.data, "insert into stampede_probe_test default values", [])
      # A busy session shares its numbers with pg_stat_database only now and
      # then, about once a second, which a short test on a slow machine can
      # miss entirely. This shares them after every insert.
      Postgrex.query!(vu.data, "select pg_stat_force_next_flush()", [])
      Process.sleep(20)
    end
  end

  @tag :postgres
  test "reads Postgres's own numbers with the app's repo settings, outside its pool" do
    Application.put_env(:stampede, :ecto_repos, [PostgresRepo])
    on_exit(fn -> Application.delete_env(:stampede, :ecto_repos) end)

    result = Stampede.run(Writing, vus: 2, duration: 4_000, probe: node())

    databases = for %{server: %{database: database}} <- result.timeline, do: database
    assert Enum.any?(databases, &(&1.commits > 0 and &1.writes > 0))
    assert Enum.all?(databases, &is_map(&1.waits))
    assert %{commits: commits, writes: writes, connections: connections} = result.server.database
    assert commits > 0 and writes > 0 and connections >= 1
    assert result.server.pool.size == 3

    # Read once at the start. The test database may be tuned, so only the shape is known.
    assert %{"shared_buffers" => %{value: value, default: default}, "max_connections" => _} =
             result.server.database.settings

    assert is_binary(value) and is_boolean(default)
    assert result.server.database.wal > 0
  end

  defmodule Reading do
    use Stampede.Scenario

    @sql "select pg_sleep(0.005), $1::int as n"

    @impl true
    def setup(_opts) do
      {:ok, conn} = Postgrex.start_link(Stampede.TestPostgres.opts())
      conn
    end

    # Times the query as Ecto would, under the repo's telemetry prefix.
    @impl true
    def run(vu) do
      started = System.monotonic_time()
      Postgrex.query!(vu.data, @sql, [vu.id])

      :telemetry.execute(
        [:test, :postgres_repo, :query],
        %{total_time: System.monotonic_time() - started, queue_time: 0},
        %{query: @sql}
      )

      Process.sleep(10)
    end
  end

  @tag :postgres
  test "adds Postgres's own time and rows for each query, from pg_stat_statements" do
    Application.put_env(:stampede, :ecto_repos, [PostgresRepo])
    on_exit(fn -> Application.delete_env(:stampede, :ecto_repos) end)

    {:ok, conn} = Postgrex.start_link(Stampede.TestPostgres.opts())
    Postgrex.query!(conn, "create extension if not exists pg_stat_statements", [])

    # It can be created anywhere, but only read where Postgres preloads it,
    # which a Postgres in GitHub Actions doesn't.
    statements? =
      match?({:ok, _}, Postgrex.query(conn, "select 1 from pg_stat_statements limit 1", []))

    result =
      Stampede.run(Reading,
        probe: node(),
        thresholds: [{"iteration", p95: 60_000}],
        find_limit: [step: 2, up_to: 2, ramp: 500, hold: 3_000]
      )

    assert [query] =
             Enum.filter(result.server.queries, &(&1.query == "select pg_sleep(?), $1::int as n"))

    refute String.contains?(query[:caller] || "", "Stampede.Probe")

    if not statements? do
      assert query[:postgres] == nil
    else
      assert_statements(query, result)
    end
  end

  defp assert_statements(query, result) do
    assert %{postgres: %{calls: calls, mean: mean, rows: 1.0}} = query
    # A VU stopped at the end of the run may have run its query without timing it.
    assert (calls - query.count) in 0..2
    assert mean >= 5 and mean <= query.p95
    assert [%{queries: [_ | _] = step_queries}] = result.limit.steps

    assert %{postgres: %{calls: step_calls}} =
             Enum.find(step_queries, &(&1.query == "select pg_sleep(?), $1::int as n"))

    assert step_calls > 0 and step_calls <= calls
  end

  test "adds up what several app nodes saw, but counts their database once" do
    one = %{
      busy: 0.5,
      memory: 10,
      processes: 1,
      run_queue: 0,
      pool: %{size: 10, queries: 5, wait_ms: 2.0},
      database: %{commits: 100.0}
    }

    two = %{
      busy: 0.7,
      memory: 20,
      processes: 2,
      run_queue: 1,
      pool: %{size: 10, queries: 7, wait_ms: 9.0},
      database: %{commits: 100.0}
    }

    assert %{
             busy: 0.7,
             memory: 30,
             processes: 3,
             run_queue: 1,
             pool: pool,
             database: %{commits: 100.0}
           } =
             Stampede.Probe.merge_samples([one, two])

    assert pool == %{size: 20, queries: 12, wait_ms: 9.0}

    # What the schedulers did is the nodes' average.
    one = Map.put(one, :schedulers, %{code: 0.2, sleep: 0.8})
    two = Map.put(two, :schedulers, %{code: 0.6, sleep: 0.4})
    assert %{schedulers: %{code: code, sleep: sleep}} = Stampede.Probe.merge_samples([one, two])
    assert_in_delta code, 0.4, 1.0e-9
    assert_in_delta sleep, 0.6, 1.0e-9

    # Whichever node sent Postgres's settings that second, they're kept.
    settings = %{"work_mem" => %{value: "4MB", default: true}}
    two = put_in(two, [:database, :settings], settings)

    assert %{database: %{commits: 100.0, settings: ^settings}} =
             Stampede.Probe.merge_samples([one, two])
  end

  defmodule Clogged do
    use Stampede.Scenario

    @impl true
    def run(vu) do
      pid = :persistent_term.get({__MODULE__, :target})
      for _ <- 1..200, do: send(pid, vu.id)
      Process.sleep(5_000)
    end
  end

  test "finds the longest message queues" do
    # Never reads its messages, as a process that can't keep up wouldn't.
    pid = spawn_link(fn -> Process.sleep(:infinity) end)
    :persistent_term.put({Clogged, :target}, pid)

    result = Stampede.run(Clogged, vus: 2, duration: 2_500, probe: node())

    assert [%{length: length, process: process} | _] = result.server.queues
    assert length >= 200
    assert is_binary(process)
  end

  describe "inside the app" do
    alias Stampede.Test.Crunching

    # The agent looks for the busiest processes every 5 seconds, and profiles
    # used to sample those of the last look, from before the processes a
    # --find-limit step had just started. Here the work starts after the
    # second look, about a second in, and the next is at about 6 seconds.
    test "profiles the processes busy as the profile starts, not at the last look" do
      clogged = spawn(fn -> receive(do: (:stop -> :ok)) end)
      for n <- 1..200, do: send(clogged, {:pile, n})

      try do
        result =
          Stampede.run(Crunching,
            stages: [{2_000, 0}, {100, 2}, {2_400, 2}],
            probe: node(),
            profile: [at: [3_000], for: 1_500]
          )

        assert [%{function: "Stampede.TestHot.spin/2"} | _] = result.server.profile.functions
      after
        send(clogged, :stop)
      end
    end

    test "finds the hot function first, the line it's on, and the kind of process it ran in" do
      result =
        Stampede.run(Crunching,
          vus: 4,
          duration: 4_000,
          probe: node(),
          profile: [at: [1_500], for: 2_000]
        )

      profile = result.server.profile
      assert profile.windows == 1
      assert profile.samples > 0

      assert [%{function: "Stampede.TestHot.spin/2", self: self, line: line} | _] =
               profile.functions

      assert self >= 0.5
      assert line =~ ~r"test/support/endpoint.ex:\d+"
      assert [%{kind: "Stampede.TestChannel.join/3"} | _] = profile.kinds
      assert [%{frames: ["Stampede.TestChannel.join/3" | _]} | _] = profile.stacks

      # Phoenix names a channel's process after the channel.
      assert [%{kind: "Stampede.TestChannel.join/3", share: share, processes: 4} | _] =
               result.server.work.kinds

      assert share >= 0.5

      # The seconds it profiled are marked.
      profiled = Enum.filter(result.timeline, &Map.get(&1, :profiled?))
      assert length(profiled) in 1..3
      assert Enum.all?(profiled, &(&1.at > 1_500))
    end

    test "says what the schedulers spent their time on, every second" do
      result = Stampede.run(Crunching, vus: 2, duration: 2_500, probe: node())

      for %{server: %{schedulers: shares}} <- result.timeline do
        assert_in_delta shares |> Map.values() |> Enum.sum(), 1.0, 1.0e-6
      end

      assert result.server.schedulers.code > 0
      # Not asked for, and not a --find-limit run.
      assert result.server.profile == nil
    end

    test "profiles each step of a --find-limit run, and judges it without those seconds" do
      result =
        Stampede.run(Crunching,
          probe: node(),
          thresholds: [{"crunched", count: 1_000_000}],
          find_limit: [step: 1, up_to: 2, ramp: 500, hold: 4_000],
          profile: [for: 1_500]
        )

      assert [one, two] = result.limit.steps

      for step <- [one, two] do
        assert step.profiled in 1..3
        assert [%{function: "Stampede.TestHot.spin/2"} | _] = step.profile.functions
        assert [%{kind: "Stampede.TestChannel.join/3"} | _] = step.work.kinds
        assert step.schedulers.code > 0
      end

      # A count over the step's judged seconds is less than over all of them.
      judged = one.metrics["crunched"].count

      all =
        for %{at: at, metrics: %{"crunched" => c}} <- result.timeline,
            at <= one.to + 100,
            do: c.count

      assert judged < Enum.sum(all)
    end

    test "names the hot function in the verdict of the step that failed" do
      result =
        Stampede.run(Crunching,
          probe: node(),
          thresholds: [{"channel.push", p95: 0.001}],
          find_limit: [step: 2, up_to: 4, ramp: 500, hold: 3_500],
          profile: [for: 1_500]
        )

      headline = Stampede.Reporter.limit_headline(result.limit)
      assert headline =~ "spent"
      assert headline =~ "Stampede.TestHot.spin/2"
      assert Stampede.Reporter.format(result) =~ "where the busiest processes were"
    end

    test "doesn't profile when told not to" do
      result =
        Stampede.run(Crunching,
          probe: node(),
          thresholds: [{"crunched", count: 1_000_000}],
          find_limit: [step: 1, up_to: 1, ramp: 500, hold: 3_000],
          profile: false
        )

      assert [%{profiled: 0, profile: nil}] = result.limit.steps
      refute Enum.any?(result.timeline, &Map.get(&1, :profiled?))
    end
  end

  defmodule Asking do
    use Stampede.Scenario

    @impl true
    def run(vu) do
      native = System.convert_time_unit(2, :millisecond, :native)
      email = "user#{vu.id}@example.com"

      :telemetry.execute(
        [:my, :repo, :query],
        %{total_time: native, queue_time: 0},
        %{query: "select * from users where email = '#{email}'", params: [email]}
      )

      :telemetry.execute(
        [:my, :repo, :query],
        %{total_time: native * 10, queue_time: 0},
        %{query: "select * from posts where user_id = $1", params: [vu.id]}
      )

      Process.sleep(20)
    end
  end

  test "times the app's queries by their SQL, without the values in them" do
    Application.put_env(:stampede, :ecto_repos, [Repo])
    on_exit(fn -> Application.delete_env(:stampede, :ecto_repos) end)

    result = Stampede.run(Asking, vus: 3, duration: 1_000, probe: node())
    json = Stampede.Reporter.to_json(result)

    assert [posts, users] = result.server.queries
    assert %{query: "select * from posts where user_id = $1"} = posts
    assert %{query: "select * from users where email = ?"} = users
    # A VU stopped at the end of the run may have sent one and not the other.
    assert abs(posts.count - users.count) <= 3
    assert posts.p50 >= 19 and posts.p50 <= 21
    refute json =~ "example.com"
  end

  test "counts what the app does from the moment it starts" do
    probes = Stampede.Probe.start(node())
    # As Phoenix sends it, so that Phoenix's own logger takes it too.
    socket = %{topic: "room:1", private: %{}}
    metadata = %{socket: socket, result: :ok, params: %{}}
    :telemetry.execute([:phoenix, :channel_joined], %{duration: 1_000}, metadata)
    [done] = Stampede.Probe.stop(probes)

    assert Stampede.Metrics.count(done.rows, "server.channel.join") == 1
  end

  test "leaves nothing behind" do
    Stampede.run(Observed, vus: 1, duration: 300, probe: node())

    handlers = :telemetry.list_handlers([:phoenix, :channel_joined])
    refute Enum.any?(handlers, &match?({Stampede.Probe.Agent, _pid}, &1.id))
    assert Process.info(self(), :messages) == {:messages, []}
    # Microstate accounting is back as it was.
    assert :erlang.system_flag(:microstate_accounting, false) == false
  end

  test "raises when it can't reach the node" do
    assert_raise ArgumentError, ~r/could not connect|to be named/, fn ->
      Stampede.run(Observed, vus: 1, duration: 100, probe: :"nobody@127.0.0.1")
    end
  end

  describe "on another node" do
    @describetag :distributed

    setup do
      {:ok, peer, node} =
        :peer.start(%{
          name: :peer.random_name(~c"stampede-probed"),
          host: ~c"127.0.0.1",
          longnames: true
        })

      # Elixir, but neither Stampede nor telemetry, like an app we know
      # nothing about.
      :ok = :erpc.call(node, :code, :add_paths, [[:code.lib_dir(:elixir) ++ ~c"/ebin"]])

      on_exit(fn ->
        try do
          :peer.stop(peer)
        catch
          # The test that takes the node down has already stopped it.
          :exit, _reason -> :ok
        end
      end)

      %{peer: node}
    end

    test "loads its code there, and removes it after", %{peer: peer} do
      assert :erpc.call(peer, :code, :is_loaded, [Stampede.Metrics]) == false

      result = Stampede.run(Observed, vus: 1, duration: 2_500, probe: peer)

      assert result.server.nodes == [Atom.to_string(peer)]
      assert result.server.processes > 0
      assert :erpc.call(peer, :code, :is_loaded, [Stampede.Metrics]) == false
      assert :erpc.call(peer, :code, :is_loaded, [Stampede.Probe.Agent]) == false
    end

    test "profiles the app there, and leaves none of it behind", %{peer: peer} do
      {:ok, _apps} = :erpc.call(peer, :application, :ensure_all_started, [:elixir])

      source = """
      defmodule Stampede.ProbeTest.Spinner do
        def spin(n), do: spin(n + 1)
      end
      """

      [{spinner, _binary}] = :erpc.call(peer, Code, :compile_string, [source])
      :erpc.call(peer, :erlang, :spawn, [spinner, :spin, [0]])

      result =
        Stampede.run(Observed,
          vus: 1,
          duration: 4_000,
          probe: peer,
          profile: [at: [1_500], for: 1_500]
        )

      assert [%{function: "Stampede.ProbeTest.Spinner.spin/1", self: self} | _] =
               result.server.profile.functions

      assert self > 0.9
      assert [%{kind: "Stampede.ProbeTest.Spinner.spin/1"} | _] = result.server.work.kinds

      for module <- [Stampede.Probe.Agent, Stampede.Probe.Profiler, Stampede.Probe.Work] do
        assert :erpc.call(peer, :code, :is_loaded, [module]) == false
      end

      assert :erpc.call(peer, :erlang, :system_flag, [:microstate_accounting, false]) == false
    end

    @tag :tmp_dir
    test "uses its own code over another version of Stampede's there, and puts that back", %{
      peer: peer,
      tmp_dir: tmp_dir
    } do
      {:ok, _apps} = :erpc.call(peer, :application, :ensure_all_started, [:elixir])

      # Another version, loaded from a file as a dependency's would be.
      source = """
      defmodule Stampede.Probe.Work do
        def other_version?, do: true
      end
      """

      [{module, binary}] = :erpc.call(peer, Code, :compile_string, [source])
      :erpc.call(peer, :code, :delete, [module])
      :erpc.call(peer, :code, :purge, [module])
      File.write!(Path.join(tmp_dir, "Elixir.Stampede.Probe.Work.beam"), binary)
      true = :erpc.call(peer, :code, :add_patha, [to_charlist(tmp_dir)])
      {:module, ^module} = :erpc.call(peer, :code, :load_file, [module])

      result = Stampede.run(Observed, vus: 1, duration: 2_500, probe: peer)

      assert result.server.processes > 0
      assert [_ | _] = result.server.work.kinds
      assert :erpc.call(peer, Stampede.Probe.Work, :other_version?, [])
    end

    test "notices when the app's node goes down, and keeps what it timed", %{peer: peer} do
      Task.start(fn ->
        Process.sleep(1_500)
        :erpc.cast(peer, :erlang, :halt, [])
      end)

      result = Stampede.run(Observed, vus: 1, duration: 2_500, probe: peer)

      assert result.server.lost == [Atom.to_string(peer)]
      assert result.server.nodes == [Atom.to_string(peer)]
    end

    test "its agent stops by itself when the run goes away", %{peer: peer} do
      high_priority = fn ->
        for pid <- :erpc.call(peer, :erlang, :processes, []),
            :erpc.call(peer, Process, :info, [pid, :priority]) == {:priority, :high},
            do: pid
      end

      before = high_priority.()

      {pid, ref} =
        spawn_monitor(fn -> Stampede.run(Observed, vus: 1, duration: 10_000, probe: peer) end)

      Process.sleep(500)
      assert [_agent] = high_priority.() -- before

      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      Process.sleep(300)
      assert high_priority.() -- before == []
    end
  end
end
