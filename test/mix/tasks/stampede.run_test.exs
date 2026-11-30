defmodule Mix.Tasks.Stampede.RunTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  @moduletag :tmp_dir

  defp write_scenario!(tmp_dir, name, body) do
    path = Path.join(tmp_dir, "#{name}.exs")

    File.write!(path, """
    defmodule Stampede.TaskTest.#{name} do
      use Stampede.Scenario
    #{body}
    end
    """)

    path
  end

  test "runs the scenarios in a file and prints a summary", %{tmp_dir: tmp_dir} do
    path =
      write_scenario!(tmp_dir, "Napping", """
        @impl true
        def run(_vu), do: Process.sleep(10)
      """)

    output =
      capture_io(fn ->
        Mix.Tasks.Stampede.Run.run([path, "--vus", "2", "--duration", "200ms"])
      end)

    assert output =~ "Stampede.TaskTest.Napping ran for 0.2s"
    assert output =~ ~r/iteration\s+\d+/
  end

  test "runs the scenarios at the same time with --parallel", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "mixed.exs")

    File.write!(path, """
    for name <- [Reading, Posting] do
      defmodule Module.concat(Stampede.TaskTest, name) do
        use Stampede.Scenario

        @impl true
        def run(_vu), do: Process.sleep(10)
      end
    end
    """)

    started_at = System.monotonic_time(:millisecond)

    output =
      capture_io(fn ->
        Mix.Tasks.Stampede.Run.run([path, "--parallel", "--vus", "2", "--duration", "1s"])
      end)

    assert System.monotonic_time(:millisecond) - started_at < 1_800
    assert output =~ ~r/1.0s  Stampede.TaskTest.Reading  vus: 2/
    assert output =~ ~r/1.0s  Stampede.TaskTest.Posting  vus: 2/
    assert output =~ "Stampede.TaskTest.Reading ran for"
    assert output =~ "Stampede.TaskTest.Posting ran for"
  end

  test "exits with status 1 when a threshold fails", %{tmp_dir: tmp_dir} do
    path =
      write_scenario!(tmp_dir, "Strict", """
        @impl true
        def options, do: [duration: 100, graceful_stop: 10_000, thresholds: [{"iteration", count: 0}]]

        @impl true
        def run(_vu), do: Process.sleep(10)
      """)

    assert catch_exit(capture_io(fn -> Mix.Tasks.Stampede.Run.run([path]) end)) == {:shutdown, 1}
  end

  test "finds the limit with --find-limit and writes a badge", %{tmp_dir: tmp_dir} do
    path =
      write_scenario!(tmp_dir, "Limited", """
        @impl true
        def options, do: [thresholds: [{"latency", p95: 25}]]

        @impl true
        def run(vu) do
          Stampede.record("latency", vu.id * 10)
          Process.sleep(20)
        end
      """)

    badge = Path.join(tmp_dir, "badge.svg")

    args =
      ~w(--find-limit --start 1 --step 1 --up-to 2 --hold 2s --badge) ++ [badge, path]

    output = capture_io(fn -> Mix.Tasks.Stampede.Run.run(args) end)

    assert output =~ "step  1 VUs: held"
    assert output =~ "Held 2 VUs, the most it was asked to try"
    assert output =~ "Wrote the badge to #{badge}"
    assert File.read!(badge) =~ ~s(aria-label="load tested: 2+ VUs")
  end

  test "watches the app's nodes with --probe", %{tmp_dir: tmp_dir} do
    path =
      write_scenario!(tmp_dir, "Probed", """
        @impl true
        def run(_vu), do: Process.sleep(20)
      """)

    args = ["--vus", "1", "--duration", "1500ms", "--probe", to_string(node()), path]
    output = capture_io(fn -> Mix.Tasks.Stampede.Run.run(args) end)

    assert output =~ ~r/\n  server\n    .* at its busiest: schedulers \d+% busy, /
    assert output =~ "    scheduler time: "
  end

  test "profiles the app at the times given", %{tmp_dir: tmp_dir} do
    path =
      write_scenario!(tmp_dir, "Profiled", """
        @impl true
        def run(_vu), do: Enum.sum(1..20_000)
      """)

    out = Path.join(tmp_dir, "results.json")

    args =
      ["--vus", "2", "--duration", "3s", "--probe", to_string(node())] ++
        ["--profile-at", "500ms", "--profile-for", "1s", "--out", out, path]

    capture_io(fn -> Mix.Tasks.Stampede.Run.run(args) end)

    [result] = out |> File.read!() |> Stampede.Reporter.from_json()
    assert %{windows: 1, samples: samples} = result.server.profile
    assert samples > 0
    assert Enum.count(result.timeline, &Map.get(&1, :profiled?)) in 1..2

    assert_raise Mix.Error, ~r/without --no-profile/, fn ->
      Mix.Tasks.Stampede.Run.run(["--no-profile", "--profile-at", "1s", path])
    end
  end

  test "raises on invalid arguments", %{tmp_dir: tmp_dir} do
    assert_raise Mix.Error, ~r/Expected a scenario file/, fn -> Mix.Tasks.Stampede.Run.run([]) end

    assert_raise Mix.Error, ~r/Expected --duration/, fn ->
      Mix.Tasks.Stampede.Run.run(["scenario.exs", "--duration", "soon"])
    end

    assert_raise Mix.Error, ~r/Could not find scenario file/, fn ->
      Mix.Tasks.Stampede.Run.run([Path.join(tmp_dir, "missing.exs")])
    end

    path = Path.join(tmp_dir, "empty.exs")
    File.write!(path, "defmodule Stampede.TaskTest.Empty do\nend\n")

    assert_raise Mix.Error, ~r/No module in .* implements Stampede.Scenario/, fn ->
      Mix.Tasks.Stampede.Run.run([path])
    end

    assert_raise Mix.Error, ~r/--find-limit without --vus, --rate or --duration/, fn ->
      Mix.Tasks.Stampede.Run.run([path, "--find-limit", "--vus", "1"])
    end

    assert_raise Mix.Error, ~r/--start, --step, --up-to and --hold only along with/, fn ->
      Mix.Tasks.Stampede.Run.run([path, "--step", "10"])
    end

    assert_raise Mix.Error, ~r/Expected --step to be a number, got: lots/, fn ->
      Mix.Tasks.Stampede.Run.run([path, "--find-limit", "--step", "lots"])
    end

    assert_raise Mix.Error, ~r/Expected either --vus or --rate/, fn ->
      Mix.Tasks.Stampede.Run.run([path, "--vus", "1", "--rate", "1"])
    end

    assert_raise Mix.Error, ~r/Could not connect to nobody@127.0.0.1|named node/, fn ->
      Mix.Tasks.Stampede.Run.run([path, "--nodes", "nobody@127.0.0.1"])
    end
  end

  test "runs at a rate and writes the results as JSON and HTML", %{tmp_dir: tmp_dir} do
    path =
      write_scenario!(tmp_dir, "Steady", """
        @impl true
        def options, do: [vus: 5, duration: 5_000]

        @impl true
        def run(_vu), do: Process.sleep(10)
      """)

    out = Path.join(tmp_dir, "results.json")
    html = Path.join(tmp_dir, "report.html")

    capture_io(fn ->
      Mix.Tasks.Stampede.Run.run([
        path,
        "--rate",
        "20",
        "--duration",
        "500ms",
        "--out",
        out,
        "--html",
        html
      ])
    end)

    assert [%{"scenario" => "Stampede.TaskTest.Steady", "duration" => duration} = result] =
             out |> File.read!() |> JSON.decode!()

    assert duration in 500..600
    assert result["metrics"]["iteration"]["count"] in 8..10
    assert File.read!(html) =~ "<h2>Stampede.TaskTest.Steady</h2>"
  end
end
