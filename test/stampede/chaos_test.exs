defmodule Stampede.ChaosTest do
  # Chaos kills and suspends processes on this node, which runs the test app.
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Stampede.{Chaos, Reporter}
  alias Stampede.Test.Staying

  describe "new!/3" do
    test "takes nothing unless the run asks for chaos" do
      scenario = [[at: 1_000, kill: Some.Process]]
      assert Chaos.new!(nil, scenario, [node()]) == []
      assert Chaos.new!(false, scenario, [node()]) == []
      assert [%{kind: :kill, at: 1_000, on: [node]}] = Chaos.new!(true, scenario, [node()])
      assert node == node()
    end

    test "checks each action, and orders them by time" do
      actions = [
        [at: [second: 30], suspend: MyApp.Tally, for: [second: 5]],
        [at: 1_000, kill_kind: "MyAppWeb.RoomChannel.join/3", count: 10],
        [at: 2_000, run: "docker restart db"]
      ]

      assert [kind, run, suspend] = Chaos.new!(actions, nil, [node()])
      assert kind.description == "kill 10 MyAppWeb.RoomChannel.join/3 processes on #{node()}"
      assert run.description == "run `docker restart db`"
      assert suspend.description == "suspend MyApp.Tally for 5s on #{node()}"
      assert suspend.for == 5_000
    end

    test "takes a node down only when it's named and probed" do
      assert_raise ArgumentError, ~r/the app's node, not this one/, fn ->
        Chaos.new!([[at: 1, kill_node: node()]], nil, [node()])
      end

      assert_raise ArgumentError, ~r/to be one of the nodes probed/, fn ->
        Chaos.new!([[at: 1, stop_node: :app@elsewhere]], nil, [node()])
      end

      assert_raise ArgumentError, ~r/to name a node/, fn ->
        Chaos.new!([[at: 1, kill_node: true]], nil, [:app@h])
      end

      assert [%{description: "kill node app@h"}] =
               Chaos.new!([[at: 1, kill_node: :app@h]], nil, [:app@h])
    end

    test "raises on actions it can't take" do
      for {action, message} <- [
            {[kill: A], ~r/to have :at/},
            {[at: 1], ~r/to have one of/},
            {[at: 1, kill: A, run: "x"], ~r/to have one of/},
            {[at: 1, suspend: A], ~r/to come with :for/},
            {[at: 1, kill: "name"], ~r/to be a registered name/},
            {[at: 1, kill_kind: "K", count: 0], ~r/positive integer/},
            {[at: 1, split: {:a@h, :a@h}, for: 1], ~r/two of the app's nodes/},
            {[at: 1, split: {:a@h, :b@h}, for: 1], ~r/to be probed/},
            {[at: 1, run: ""], ~r/a shell command/},
            {[at: 1, kill: A, on: :other@h], ~r/to be probed/}
          ] do
        assert_raise ArgumentError, message, fn -> Chaos.new!([action], nil, [node()]) end
      end

      assert_raise ArgumentError, ~r/come with :probe/, fn ->
        Chaos.new!([[at: 1, kill: A]], nil, [])
      end
    end
  end

  test "kills channel processes, and says what the users saw" do
    result =
      Stampede.run(Staying,
        vus: 4,
        duration: 7_000,
        probe: node(),
        chaos: [[at: 1_500, kill_kind: "Stampede.TestChannel.join/3", count: 2]]
      )

    assert [action] = result.chaos
    assert %{kind: "kill_kind", ok?: true, detail: "killed 2 of 4 on " <> _} = action
    assert action.at >= 1_500 and action.at < 3_000
    # The two VUs whose channel was killed find out when their next push fails.
    assert action.errors == 2
    assert [%{count: 2, message: "** (MatchError) " <> _}] = action.error_kinds
    assert %{count: 2} = action.rejoin
    assert action.disconnects == 0
    assert action.metric == "delivery.latency"
    # The app's own count: 4 joins, and the 2 rejoins.
    assert result.metrics["server.channel.join"].count == 6
    assert result.metrics["channel.join"].count == 6
    assert is_integer(action.recovered_in)

    assert [%{chaos: ["kill 2 Stampede.TestChannel.join/3 processes on " <> _]}] =
             Enum.filter(result.timeline, &Map.has_key?(&1, :chaos))

    summary = Reporter.format(result)
    assert summary =~ "\n  chaos\n"
    assert summary =~ "rejoined in"
    assert summary =~ "2 errors (2x ** (MatchError) no match of right hand side value"
    assert summary =~ "back to before in"

    html = Reporter.to_html(result)
    assert html =~ "<h3>Chaos</h3>"
    assert html =~ ~s(<line class="chaos")
    assert [back] = result |> Reporter.to_json() |> Reporter.from_json()
    assert back.chaos == result.chaos
  end

  defmodule Tally do
    use GenServer

    def start_link(_), do: GenServer.start_link(__MODULE__, 0, name: __MODULE__)
    def init(count), do: {:ok, count}
    def handle_call(:add, _from, count), do: {:reply, count + 1, count + 1}
  end

  defmodule Counting do
    use Stampede.Scenario

    @impl true
    def run(_vu) do
      Stampede.measure("tally", fn -> GenServer.call(Tally, :add, 300) end)
      Process.sleep(20)
    end
  end

  test "suspends a process, which times calls out until it's back" do
    start_supervised!(Tally)

    result =
      Stampede.run(Counting,
        vus: 3,
        duration: 7_000,
        probe: node(),
        chaos: [[at: 1_000, suspend: Tally, for: 1_000]]
      )

    assert [%{ok?: true, detail: "suspended " <> _} = action] = result.chaos
    assert action.errors >= 3

    assert [
             %{
               message:
                 "** (exit) exited in: GenServer.call(Stampede.ChaosTest.Tally, :add, 300)" <> _
             }
             | _
           ] =
             action.error_kinds

    assert action.metric == "iteration"
    assert is_integer(action.recovered_in) and action.recovered_in < 4_000
    assert Process.whereis(Tally) |> :sys.get_status() |> elem(0) == :status
  end

  test "kills a named process, and says so when users don't recover" do
    {:ok, pid} = Tally.start_link([])
    Process.unlink(pid)

    result =
      Stampede.run(Counting,
        vus: 2,
        duration: 3_500,
        probe: node(),
        chaos: [[at: 1_000, kill: Tally]]
      )

    assert [%{ok?: true, detail: "killed " <> _} = action] = result.chaos
    assert action.errors > 10
    assert action.recovered_in == nil
    assert Reporter.format(result) =~ "not back to before within"
    refute Process.whereis(Tally)
  end

  test "doesn't take users waiting to try again for a recovery" do
    {:ok, pid} = Tally.start_link([])
    Process.unlink(pid)

    # With Tally gone for good, the VUs back off longer after each failure,
    # and seconds go by with no errors, and nothing done either.
    result =
      Stampede.run(Counting,
        vus: 2,
        duration: 12_000,
        probe: node(),
        chaos: [[at: 1_000, kill: Tally]]
      )

    assert [action] = result.chaos
    assert action.recovered_in == nil
  end

  test "says when the process it killed was a supervisor" do
    {:ok, sup} = Supervisor.start_link([Tally], strategy: :one_for_one, name: TallySup)
    Process.unlink(sup)

    result =
      Stampede.run(Counting,
        vus: 1,
        duration: 2_000,
        probe: node(),
        chaos: [[at: 500, kill: TallySup]]
      )

    assert [%{ok?: true, detail: "killed the supervisor " <> _}] = result.chaos
  end

  test "says when an action didn't work, and runs commands on this machine" do
    result =
      Stampede.run(Counting,
        vus: 1,
        duration: 2_500,
        probe: node(),
        chaos: [
          [at: 500, kill: NotRunning],
          [at: 1_000, run: "echo first; echo broke something"],
          [at: 1_500, run: "exit 3"]
        ]
      )

    assert [missing, echo, failed] = result.chaos
    assert %{ok?: false, detail: "NotRunning wasn't running on " <> _} = missing
    assert %{ok?: true, detail: "exit status 0: broke something"} = echo
    assert %{ok?: false, detail: "exit status 3"} = failed

    assert Reporter.format(result) =~
             "kill NotRunning on #{node()}, which failed: NotRunning wasn't running"
  end

  defmodule Breaking do
    use Stampede.Scenario

    @impl true
    def options, do: [vus: 1, duration: 300, chaos: [[at: 100, run: "true"]]]

    @impl true
    def run(_vu), do: Process.sleep(10)
  end

  test "skips a scenario's own chaos unless the run asks for it" do
    errors = capture_io(:stderr, fn -> assert %{chaos: nil} = Stampede.run(Breaking) end)

    assert errors =~
             "Skipping the 1 chaos actions of Stampede.ChaosTest.Breaking, run with --chaos"

    assert %{chaos: [%{action: "run `true`", ok?: true}]} = Stampede.run(Breaking, chaos: true)
  end

  test "raises for chaos in a --find-limit run" do
    assert_raise ArgumentError, ~r/without :find_limit/, fn ->
      Stampede.run(Counting,
        probe: node(),
        thresholds: [{"tally", p95: 100}],
        find_limit: true,
        chaos: [[at: 1, run: "true"]]
      )
    end
  end

  describe "on other nodes" do
    @describetag :distributed

    setup do
      peers =
        for name <- ~w(stampede-chaos-a stampede-chaos-b) do
          {:ok, peer, node} =
            :peer.start(%{
              name: :peer.random_name(to_charlist(name)),
              host: ~c"127.0.0.1",
              longnames: true,
              # Hidden, so this node stays out of their cluster, as a
              # probe's is.
              args: [~c"-setcookie", to_charlist(Node.get_cookie()), ~c"-hidden"]
            })

          :ok = :erpc.call(node, :code, :add_paths, [:code.get_path()])
          {peer, node}
        end

      on_exit(fn ->
        for {peer, _node} <- peers do
          try do
            :peer.stop(peer)
          catch
            :exit, _reason -> :ok
          end
        end
      end)

      [{_, a}, {_, b}] = peers
      true = :erpc.call(a, Node, :connect, [b])
      %{a: a, b: b}
    end

    test "splits two of the app's nodes for a while, then joins them again", %{a: a, b: b} do
      parent = self()

      watcher =
        spawn(fn ->
          for _ <- 1..30 do
            send(
              parent,
              {:connected, :erpc.call(a, Node, :list, [:connected]) |> Enum.member?(b)}
            )

            Process.sleep(100)
          end
        end)

      result =
        Stampede.run(Stampede.Test.Observed,
          vus: 1,
          duration: 3_500,
          probe: [a, b],
          chaos: [[at: 1_000, split: {a, b}, for: 1_000]]
        )

      Process.exit(watcher, :kill)
      seen = collect_connected([])

      assert [%{ok?: true, detail: detail}] = result.chaos
      assert detail =~ "disconnected from #{b} on #{a}"
      # Connected, then not, then connected again.
      assert seen |> Enum.dedup() |> Enum.take(3) == [true, false, true]
      assert b in :erpc.call(a, Node, :list, [:connected])
    end

    test "kills a node it was told to, and the probe sees it go", %{a: a, b: b} do
      result =
        Stampede.run(Stampede.Test.Observed,
          vus: 1,
          duration: 2_500,
          probe: [a, b],
          chaos: [[at: 1_000, kill_node: b]]
        )

      assert [%{ok?: true, detail: "halted " <> _}] = result.chaos
      assert result.server.lost == [Atom.to_string(b)]
    end
  end

  defp collect_connected(acc) do
    receive do
      {:connected, connected?} -> collect_connected([connected? | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
