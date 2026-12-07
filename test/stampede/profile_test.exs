defmodule Stampede.ProfileTest do
  use ExUnit.Case, async: true

  alias Stampede.Profile
  alias Stampede.Probe.{Queries, Work}

  # A profile as an agent sends it.
  defp raw(stacks, opts \\ []) do
    %{
      milliseconds: Keyword.get(opts, :milliseconds, 5_000),
      processes: Keyword.get(opts, :processes, 10),
      running: Keyword.get(opts, :running, length(stacks)),
      idle: Keyword.get(opts, :idle, 0),
      work: stacks |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
      dropped: 0,
      stacks: stacks,
      lines: Keyword.get(opts, :lines, []),
      platform: Keyword.get(opts, :platform, [])
    }
  end

  describe "summary/1" do
    test "shares each function's own work and its work with what it called" do
      profile =
        [
          {["K", "A.a/0", "B.b/0"], 30},
          {["K", "A.a/0"], 10},
          {["J", "C.c/0"], 60}
        ]
        |> raw()
        |> List.wrap()
        |> Profile.merge()
        |> Profile.summary()

      functions = Map.new(profile.functions, &{&1.function, &1})
      assert functions["C.c/0"].self == 0.6
      assert functions["B.b/0"].self == 0.3
      assert functions["A.a/0"].self == 0.1
      assert functions["A.a/0"].total == 0.4
      assert hd(profile.functions).function == "C.c/0"
      assert profile.kinds == [%{kind: "J", share: 0.6}, %{kind: "K", share: 0.4}]
      assert [%{frames: ["J", "C.c/0"], count: 60} | _] = profile.stacks
    end

    test "counts a function that recursed once per sample" do
      profile =
        [{["K", "A.a/1", "A.a/1", "A.a/1"], 10}, {["K", "B.b/0"], 10}]
        |> raw()
        |> List.wrap()
        |> Profile.merge()
        |> Profile.summary()

      a = Enum.find(profile.functions, &(&1.function == "A.a/1"))
      assert a.total == 0.5
      assert a.self == 0.5
    end

    test "names the app's function that called one of Erlang's or Elixir's" do
      profile =
        [
          {["K", ":proc_lib.init_p/5", "MyApp.Hot.handle_call/3", "Enum.reduce_range/5"], 90},
          {["K", ":proc_lib.init_p/5", "MyApp.Hot.other/0"], 10}
        ]
        |> raw(
          platform: [":proc_lib.init_p/5", "Enum.reduce_range/5"],
          lines: [
            {"Enum.reduce_range/5", [{"lib/enum.ex:4656", 90}]},
            {"MyApp.Hot.handle_call/3",
             [{"lib/my_app/hot.ex:8", 80}, {"lib/my_app/hot.ex:9", 10}]}
          ]
        )
        |> List.wrap()
        |> Profile.merge()
        |> Profile.summary()

      assert [hot | _] = profile.functions

      assert hot == %{
               function: "Enum.reduce_range/5",
               self: 0.9,
               total: 0.9,
               line: "lib/enum.ex:4656",
               caller: "MyApp.Hot.handle_call/3",
               caller_line: "lib/my_app/hot.ex:8"
             }

      # The app's own function needs no caller.
      other = Enum.find(profile.functions, &(&1.function == "MyApp.Hot.other/0"))
      assert other.caller == nil
      assert profile.platform == [":proc_lib.init_p/5", "Enum.reduce_range/5"]
    end

    test "has no functions when no work was sampled" do
      profile =
        [] |> raw(running: 3, idle: 7) |> List.wrap() |> Profile.merge() |> Profile.summary()

      assert %{functions: [], stacks: [], samples: 3, idle: 7} = profile
      assert Profile.summary(nil) == nil
      assert Profile.merge([nil]) == nil
    end
  end

  test "merges profiles from several windows and nodes" do
    one = raw([{["K", "A.a/0"], 10}], processes: 50, running: 4, idle: 1)
    two = raw([{["K", "A.a/0"], 30}, {["K", "B.b/0"], 60}], processes: 20, running: 6, idle: 2)

    merged = Profile.merge([one, two])
    assert merged.work == 100
    assert merged.running == 10
    assert merged.idle == 3
    assert merged.windows == 2
    assert merged.processes == 50
    assert merged.stacks == %{["K", "A.a/0"] => 40, ["K", "B.b/0"] => 60}
  end

  test "finds the hot function past OTP's loops, when it's a real part of the work" do
    loop = %{function: ":gen_server.loop/7", self: 0.5}
    hot = %{function: "MyApp.Hot.crunch/1", self: 0.3}

    assert Profile.hot_function(%{functions: [loop, hot]}) == hot
    assert Profile.hot_function(%{functions: [loop, %{hot | self: 0.1}]}) == nil
    assert Profile.hot_function(nil) == nil
  end

  test "says nothing about a hot function from a handful of samples" do
    hot = %{function: "MyApp.Hot.crunch/1", self: 1.0}

    assert Profile.hot_function(%{functions: [hot], samples: 2}) == nil
    assert Profile.hot_function(%{functions: [hot], samples: 20}) == hot
  end

  test "keeps work scaled up from a sample within what the VM did" do
    a = spawn(fn -> :ok end)
    b = spawn(fn -> :ok end)
    entries = [{a, "Room", 100, 0}, {b, "Socket", 300, 0}]

    # 2 of 1,000 processes sampled stand for 400 * 500 reductions, but the VM
    # only did 50,000.
    work = Stampede.Probe.Work.work(entries, 50_000, 1_000, false, 1_000, MapSet.new())

    assert work.estimated?

    assert Enum.map(work.kinds, &{&1.kind, &1.reductions}) == [
             {"Socket", 37_500},
             {"Room", 12_500}
           ]

    assert Enum.map(work.kinds, & &1.processes) == [500, 500]
    assert work.unseen == 0
  end

  describe "work/1" do
    test "shares the reductions by kind, over several looks" do
      looks = [
        %{
          reductions: 100,
          kinds: [
            %{kind: "A", reductions: 60, processes: 2},
            %{kind: "B", reductions: 30, processes: 1}
          ],
          rest: 0,
          unseen: 10,
          estimated?: false
        },
        %{
          reductions: 100,
          kinds: [%{kind: "A", reductions: 90, processes: 3}],
          rest: 0,
          unseen: 10,
          estimated?: true
        }
      ]

      work = Profile.work(looks)
      assert work.reductions == 200

      assert [%{kind: "A", share: 0.75, processes: 3}, %{kind: "B", share: 0.15, processes: 1}] =
               work.kinds

      assert_in_delta work.unseen, 0.1, 1.0e-9
      assert_in_delta work.rest, 0.0, 1.0e-9
      assert work.estimated?
      assert Profile.work([]) == nil
    end

    test "adds up the same few seconds from several nodes" do
      one = %{
        milliseconds: 5_000,
        reductions: 100,
        kinds: [%{kind: "A", reductions: 80, processes: 2}],
        rest: 0,
        unseen: 20,
        estimated?: false
      }

      two = %{
        milliseconds: 5_100,
        reductions: 50,
        kinds: [%{kind: "A", reductions: 50, processes: 1}],
        rest: 0,
        unseen: 0,
        estimated?: false
      }

      assert %{
               reductions: 150,
               kinds: [%{kind: "A", reductions: 130, processes: 3}],
               unseen: 20,
               milliseconds: 5_100
             } =
               Profile.merge_work([one, two])
    end
  end

  test "averages the schedulers' states over the seconds that had them" do
    samples = [
      %{schedulers: %{code: 0.2, sleep: 0.8}},
      %{busy: 0.1},
      %{schedulers: %{code: 0.6, sleep: 0.4}}
    ]

    shares = Profile.schedulers(samples)
    assert_in_delta shares.code, 0.4, 1.0e-9
    assert_in_delta shares.sleep, 0.6, 1.0e-9
    assert Profile.schedulers([%{busy: 0.1}]) == nil
  end

  describe "queries/3" do
    setup do
      table = Queries.new()
      on_exit(fn -> if :ets.info(table) != :undefined, do: :ets.delete(table) end)
      %{table: table}
    end

    defp ms(ms), do: System.convert_time_unit(ms, :millisecond, :native)

    test "times queries by their SQL, the ones that took the most time first", %{table: table} do
      for _ <- 1..10, do: Queries.record(table, "select * from a where id = $1", ms(1))
      for _ <- 1..2, do: Queries.record(table, "select * from b", ms(20))

      [b, a] = table |> Stampede.Metrics.rows() |> Profile.queries(1_000)
      assert %{query: "select * from b", count: 2} = b
      assert b.p95 >= 19 and b.p95 <= 21
      assert %{query: "select * from a where id = $1", count: 10, rate: 10.0} = a
    end

    test "joins Postgres's own numbers for the same query", %{table: table} do
      Queries.record(table, "select   *\n from a", ms(1))
      statements = [%{query: "select * from a", calls: 4, time: 8.0, rows: 40}]

      assert [%{postgres: %{calls: 4, mean: 2.0, rows: 10.0}}] =
               table |> Stampede.Metrics.rows() |> Profile.queries(1_000, statements)
    end

    test "keeps no values written into the SQL, and times many queries together past 500", %{
      table: table
    } do
      Queries.record(table, "select * from users where email = 'a@b.co' and age > 41", ms(1))
      Queries.record(table, "select * from users where email = 'x@y.co' and age > 7", ms(1))

      assert [%{query: "select * from users where email = ? and age > ?", count: 2}] =
               table |> Stampede.Metrics.rows() |> Profile.queries(1_000)

      for n <- 1..600, do: Queries.record(table, "select #{n} from t#{n}", ms(1))
      queries = table |> Stampede.Metrics.rows() |> Profile.queries(1_000)
      assert Enum.any?(queries, &(&1.query == "other queries"))
    end

    test "is nil without queries" do
      assert Profile.queries([], 1_000) == nil
    end
  end

  test "normalizes SQL, keeping placeholders and names" do
    assert Queries.normalize(~S|SELECT t0."id" FROM "users" AS t0 WHERE (t0."id" = $1) LIMIT 10|) ==
             ~S|SELECT t0."id" FROM "users" AS t0 WHERE (t0."id" = $1) LIMIT ?|

    assert Queries.normalize("insert into x values ('it''s', -3.5, 1e3)\n\t returning id") ==
             "insert into x values (?, ?, ?) returning id"

    assert Queries.normalize("select a.b2 from t1 a") == "select a.b2 from t1 a"
    assert String.length(Queries.normalize(String.duplicate("x", 5_000))) == 1_000
  end

  test "finds the query that slowed down the most since the first step that ran it" do
    steps = [
      %{target: 10, queries: [%{query: "a", p95: 2.0}, %{query: "b", p95: 1.0}]},
      %{target: 20, queries: [%{query: "a", p95: 3.0}]},
      %{
        target: 30,
        queries: [%{query: "a", p95: 40.0}, %{query: "b", p95: 6.0}, %{query: "c", p95: 90.0}]
      }
    ]

    assert Profile.slowest_growing(steps, List.last(steps)) == %{query: "a", from: 2.0, to: 40.0}

    # Under 5ms isn't worth naming, however much it grew.
    small = put_in(steps, [Access.at(2), :queries], [%{query: "b", p95: 4.0}])
    assert Profile.slowest_growing(small, List.last(small)) == nil
    assert Profile.slowest_growing(steps, hd(steps)) == nil
  end

  describe "options!/4" do
    setup do
      %{
        plan:
          Stampede.Plan.from_options(
            vus: 1,
            duration: 60_000,
            stages: nil,
            rate: nil,
            rate_stages: nil,
            max_vus: 1
          )
      }
    end

    test "profiles each step of a --find-limit run with a probe, and nothing else by default", %{
      plan: plan
    } do
      assert Profile.options!(nil, true, true, plan) == %{at: :steps, for: 5_000}
      assert Profile.options!(nil, true, false, plan) == nil
      assert Profile.options!(true, false, true, plan) == nil
      assert Profile.options!(false, true, true, plan) == nil
    end

    test "profiles halfway through another run, or at the times given", %{plan: plan} do
      assert Profile.options!(true, true, false, plan) == %{at: [30_000], for: 5_000}

      assert Profile.options!([at: [[second: 40], 10_000], for: [second: 2]], true, false, plan) ==
               %{at: [10_000, 40_000], for: 2_000}
    end

    test "raises on what it can't use", %{plan: plan} do
      assert_raise ArgumentError, ~r/at least a second/, fn ->
        Profile.options!([for: 500], true, false, plan)
      end

      assert_raise ArgumentError, ~r/expected :profile/, fn ->
        Profile.options!(:yes, true, false, plan)
      end
    end
  end

  describe "a process's kind" do
    test "is its name, what proc_lib says it started as, its label, or what it was spawned with" do
      kind = fn name, initial_call, label, dictionary_initial ->
        Work.kind([
          {:reductions, 1},
          {:message_queue_len, 0},
          {:registered_name, name},
          {:initial_call, initial_call},
          {{:dictionary, :"$process_label"}, label},
          {{:dictionary, :"$initial_call"}, dictionary_initial}
        ])
      end

      assert kind.(MyApp.Tally, {:proc_lib, :init_p, 5}, :undefined, :undefined) == "MyApp.Tally"
      assert kind.([], {:proc_lib, :init_p, 5}, "worker", :undefined) == "worker"

      assert kind.(
               [],
               {:proc_lib, :init_p, 5},
               {Phoenix.Channel, MyAppWeb.RoomChannel, "room:1"},
               {MyAppWeb.RoomChannel, :join, 3}
             ) ==
               "MyAppWeb.RoomChannel.join/3"

      assert kind.([], {:proc_lib, :init_p, 5}, {:pool, 1}, :undefined) == "{:pool, 1}"

      assert kind.([], {:proc_lib, :init_p, 5}, :undefined, {MyAppWeb.RoomChannel, :join, 3}) ==
               "MyAppWeb.RoomChannel.join/3"

      assert kind.([], {:cowboy_clear, :connection_process, 4}, :undefined, :undefined) ==
               ":cowboy_clear.connection_process/4"
    end

    test "reads the whole dictionary on an OTP without single keys" do
      info = [
        reductions: 1,
        message_queue_len: 0,
        registered_name: [],
        initial_call: {:proc_lib, :init_p, 5},
        dictionary: ["$initial_call": {MyApp.Worker, :init, 1}]
      ]

      assert Work.kind(info) == "MyApp.Worker.init/1"
    end
  end

  test "reads what the schedulers spent their time on" do
    {on?, counters} = Work.schedulers_start()

    try do
      _ = Enum.reduce(1..200_000, 0, &(&1 + &2))
      {shares, _counters} = Work.schedulers(counters)
      assert_in_delta shares |> Map.values() |> Enum.sum(), 1.0, 1.0e-6
      assert Map.keys(shares) -- [:code, :gc, :ports, :io, :sleep, :spinning, :other] == []
      assert shares.code > 0
    after
      Work.schedulers_stop(on?)
    end
  end

  # L2: random stacks, cut into random windows, against shares worked out
  # the plain way.
  @cases 1_000

  test "shares match a plain count for random profiles" do
    seed = :erlang.phash2(make_ref())
    :rand.seed(:exsss, {seed, seed, seed})

    for case_number <- 1..@cases do
      frames = for n <- 1..8, do: "M#{n}.f/#{rem(n, 3)}"
      kinds = ["K1", "K2", "K3"]

      stacks =
        for _ <- 1..Enum.random(1..30) do
          depth = Enum.random(1..6)

          {[Enum.random(kinds) | for(_ <- 1..depth, do: Enum.random(frames))],
           Enum.random(1..1_000)}
        end

      # The same stack can come from several samplers and windows.
      windows =
        stacks
        |> Enum.chunk_every(Enum.random(1..10))
        |> Enum.map(&raw/1)

      profile = windows |> Profile.merge() |> Profile.summary()
      work = stacks |> Enum.map(&elem(&1, 1)) |> Enum.sum()

      for function <- profile.functions do
        own =
          for({frames, count} <- stacks, List.last(frames) == function.function, do: count)
          |> Enum.sum()

        with_calls =
          for({[_kind | frames], count} <- stacks, function.function in frames, do: count)
          |> Enum.sum()

        message = "case #{case_number}, seed #{seed}: #{function.function}"
        assert_in_delta function.self, own / work, 1.0e-9, message
        assert_in_delta function.total, with_calls / work, 1.0e-9, message
      end

      kind_total = profile.kinds |> Enum.map(& &1.share) |> Enum.sum()
      assert_in_delta kind_total, 1.0, 1.0e-9, "case #{case_number}, seed #{seed}"
      assert profile.windows == length(windows)
    end
  end

  # L9: the profiler against OTP's own tprof, which times every call, on the
  # same busy processes. tprof is in OTP's tools, which Mix leaves off the
  # code path.
  for dir <- Path.wildcard(Path.join(:code.lib_dir(), "tools-*/ebin")),
      do: :code.add_path(to_charlist(dir))

  defmodule Busy do
    def start, do: spawn(&loop/0)

    defp loop do
      _ = Stampede.TestHot.spin(20_000)
      _ = Enum.sum(1..2_000)
      loop()
    end
  end

  if Code.ensure_loaded?(:tprof) do
    test "finds the same function first as tprof, with about the same share" do
      pids = for _ <- 1..3, do: Busy.start()
      on_exit(fn -> Enum.each(pids, &Process.exit(&1, :kill)) end)

      targets = for pid <- pids, do: {pid, "busy"}

      ours =
        targets
        |> Stampede.Probe.Profiler.run(1_500)
        |> List.wrap()
        |> Profile.merge()
        |> Profile.summary()

      {:ok, _tprof} = :tprof.start(%{type: :call_time})

      try do
        for module <- [Stampede.TestHot, Busy, Enum, Range],
            do: :tprof.set_pattern(module, :_, :_)

        :tprof.enable_trace(pids)
        Process.sleep(1_500)
        :tprof.disable_trace(pids)
        {:call_time, rows} = :tprof.collect()

        times =
          for {module, function, arity, per_pid} <- rows, reduce: %{} do
            acc ->
              time = per_pid |> Enum.map(&elem(&1, 2)) |> Enum.sum()
              Map.update(acc, Exception.format_mfa(module, function, arity), time, &(&1 + time))
          end

        total = times |> Map.values() |> Enum.sum()
        {top, _time} = Enum.max_by(times, &elem(&1, 1))

        assert [%{function: "Stampede.TestHot.spin/2"} = first | _] = ours.functions
        assert top == "Stampede.TestHot.spin/2"
        assert_in_delta first.self, times[top] / total, 0.15
      after
        :tprof.stop()
      end
    end
  end
end
