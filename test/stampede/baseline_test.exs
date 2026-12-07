defmodule Stampede.BaselineTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Stampede.{Baseline, Reporter, Result}

  @moduletag :tmp_dir

  defp timing(p95, opts \\ []) do
    %{
      type: :timing,
      count: Keyword.get(opts, :count, 10),
      rate: 1.0,
      min: 1.0,
      mean: p95 / 2,
      p50: p95 / 2,
      p90: p95 * 0.9,
      p95: p95,
      p99: p95 * 1.1,
      max: p95 * 2
    }
  end

  defp result(metrics, opts \\ []) do
    %Result{
      scenario: Stampede.Test.Observed,
      duration: 1_000,
      metrics: metrics,
      errors: Keyword.get(opts, :errors, [])
    }
  end

  describe "combine/1" do
    test "takes the median of each number, and keeps each timing's range" do
      results = [
        result(%{"x" => timing(10.0), "n" => %{type: :counter, count: 4, rate: 4.0}},
          errors: [%{message: "boom", count: 1}]
        ),
        result(%{"x" => timing(30.0), "n" => %{type: :counter, count: 6, rate: 6.0}},
          errors: [%{message: "boom", count: 2}]
        ),
        result(%{"x" => timing(20.0), "n" => %{type: :counter, count: 5, rate: 5.0}})
      ]

      combined = Baseline.combine(results)
      assert combined.runs == 3
      assert combined.metrics["x"].p95 == 20.0
      assert combined.metrics["x"].p50 == 10.0
      assert combined.metrics["n"] == %{type: :counter, count: 5, rate: 5.0}
      assert combined.spread["x"].p95 == [10.0, 30.0]
      assert combined.errors == [%{message: "boom", count: 3}]
    end
  end

  describe "check/4" do
    setup do
      %{baseline: result(%{"x" => timing(10.0)}) |> Reporter.to_json() |> JSON.decode!()}
    end

    test "passes a timing within the limit, and fails one slower in every run", %{baseline: base} do
      within = Baseline.check(result(%{"x" => timing(11.0)}), base, [], 20)
      assert [%{metric: "x", stat: :p95, status: :pass, base: 10.0, limit: 12.0}] = within

      slower = %{result(%{"x" => timing(13.0)}) | spread: %{"x" => %{p95: [12.5, 14.0]}}}
      assert [%{status: :slower, range: [12.5, 14.0]}] = Baseline.check(slower, base, [], 20)
    end

    test "says maybe when only some runs were over the limit", %{baseline: base} do
      some = %{result(%{"x" => timing(13.0)}) | spread: %{"x" => %{p95: [11.0, 14.0]}}}
      assert [%{status: :maybe_slower}] = Baseline.check(some, base, [], 20)
    end

    test "takes thresholds relative to the baseline over the default", %{baseline: base} do
      checks = Baseline.check(result(%{"x" => timing(11.0)}), base, [{"x", :p95, 5.0}], 20)
      assert [%{change: 5.0, status: :slower}] = checks
    end

    test "says when the baseline doesn't have a timing", %{baseline: base} do
      checks = Baseline.check(result(%{"y" => timing(1.0)}), base, [{"y", :p95, 5.0}], nil)
      assert [%{metric: "y", status: :no_baseline}] = checks
    end

    test "leaves the app's own timings to thresholds", %{baseline: base} do
      checks = Baseline.check(result(%{"server.http" => timing(50.0)}), base, [], 20)
      assert checks == []
    end
  end

  test "reads thresholds relative to the baseline" do
    assert Baseline.split_thresholds([{"x", p95: "+15%", p99: 100}, {"y", count: 0}]) ==
             {[{"x", [p99: 100]}, {"y", [count: 0]}], [{"x", :p95, 15.0}]}

    assert_raise ArgumentError, ~r/like "\+15%"/, fn ->
      Baseline.split_thresholds([{"x", p95: "15 percent"}])
    end

    assert_raise ArgumentError, ~r/on a timing/, fn ->
      Baseline.split_thresholds([{"x", count: "+15%"}])
    end
  end

  defmodule Sleeping do
    use Stampede.Scenario

    @impl true
    def run(_vu) do
      Stampede.measure("work", fn ->
        Process.sleep(:persistent_term.get({__MODULE__, :ms}, 10))
      end)
    end
  end

  test "repeats a run, and checks it against a faster baseline", %{tmp_dir: dir} do
    :persistent_term.put({Sleeping, :ms}, 10)
    base = Stampede.run(Sleeping, vus: 2, duration: 400, repeat: 2)
    assert base.runs == 2
    assert %{"work" => %{p95: [_, _]}} = base.spread

    file = Path.join(dir, "base.json")
    File.write!(file, ["[", Reporter.to_json(base), "]"])

    # Unchanged, it may come out "maybe" on a busy machine, never slower.
    same =
      Stampede.run(Sleeping, vus: 2, duration: 400, repeat: 2, baseline: file, regression: 100)

    assert %{file: ^file, passed?: true, checks: checks} = same.baseline
    assert Enum.any?(checks, &(&1.metric == "work" and &1.status in ["pass", "maybe_slower"]))
    refute Enum.any?(checks, &(&1.status == "slower"))

    :persistent_term.put({Sleeping, :ms}, 30)

    slower =
      Stampede.run(Sleeping,
        vus: 2,
        duration: 400,
        repeat: 2,
        baseline: file,
        thresholds: [{"iteration", p95: "+500%"}]
      )

    refute slower.passed?
    statuses = Map.new(slower.baseline.checks, &{&1.metric, &1.status})
    assert statuses["work"] == "slower"
    # The relative threshold allows it.
    assert statuses["iteration"] == "pass"

    summary = Reporter.format(slower)
    assert summary =~ ", 2 times after a warm-up, with the median of each number"
    assert summary =~ "\n  baseline (#{file})\n"
    assert summary =~ "FAIL   work p95"
    assert summary =~ "slower in every run"
    assert Reporter.to_html(slower) =~ "<h3>Against the baseline</h3>"

    [back] = slower |> Reporter.to_json() |> Reporter.from_json()
    assert back.baseline == slower.baseline
    assert back.spread == slower.spread
  after
    :persistent_term.erase({Sleeping, :ms})
  end

  test "has nothing to compare with when the baseline is missing", %{tmp_dir: dir} do
    result = Stampede.run(Sleeping, vus: 1, duration: 200, baseline: Path.join(dir, "none.json"))
    assert %{checks: [], passed?: true} = result.baseline
    assert result.passed?
    assert Reporter.format(result) =~ "nothing to compare with in"
  end

  test "mix stampede.run fails when a run got slower than the baseline", %{tmp_dir: dir} do
    path = Path.join(dir, "sleeping.exs")

    File.write!(path, """
    defmodule Stampede.BaselineTest.Task do
      use Stampede.Scenario

      @impl true
      def run(_vu), do: Process.sleep(String.to_integer(System.get_env("SLEEP", "5")))
    end
    """)

    base = Path.join(dir, "base.json")
    args = ["--vus", "2", "--duration", "300ms", "--repeat", "2"]
    capture_io(fn -> Mix.Tasks.Stampede.Run.run(args ++ ["--out", base, path]) end)

    # The second run compiles the file again. Unloaded first, the module
    # isn't redefined, which would warn on the stderr other tests capture.
    :code.delete(Stampede.BaselineTest.Task)
    :code.purge(Stampede.BaselineTest.Task)
    System.put_env("SLEEP", "25")

    try do
      output =
        capture_io(fn ->
          assert catch_exit(Mix.Tasks.Stampede.Run.run(args ++ ["--baseline", base, path])) ==
                   {:shutdown, 1}
        end)

      assert output =~ "FAIL   iteration p95"
    after
      System.delete_env("SLEEP")
    end
  end
end
