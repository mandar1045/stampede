defmodule Mix.Tasks.Stampede.Gen.CrowdTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  @moduletag :tmp_dir

  @model %{
    "rate" => 2.5,
    "sessions" => 30,
    "seconds" => 600,
    "sample" => 0.1,
    "start" => [%{"to" => "GET /posts/:id", "p" => 1.0, "count" => 30}],
    "transitions" => %{"GET /posts/:id" => [%{"to" => "end", "p" => 1.0, "count" => 30}]},
    "lengths" => %{"p50" => 1, "p90" => 1, "p99" => 1, "max" => 1},
    "steps" => %{
      "GET /posts/:id" => %{"kind" => "http", "method" => "GET", "route" => "/posts/:id"}
    }
  }

  test "writes a scenario next to the model that walks it", %{tmp_dir: dir} do
    model = Path.join(dir, "crowd.json")
    File.write!(model, JSON.encode!(@model))

    output =
      capture_io(fn ->
        Mix.Tasks.Stampede.Gen.Crowd.run([
          model,
          "--base-url",
          "http://localhost:4100/",
          "--scale",
          "4",
          "--module",
          "MyApp.Load.Visitors"
        ])
      end)

    scenario = Path.join(dir, "crowd.exs")
    assert output =~ "Wrote #{scenario}. Put real values where it says CHANGE_ME"
    source = File.read!(scenario)
    assert source =~ "defmodule MyApp.Load.Visitors do"
    assert source =~ ~s|@base "http://localhost:4100"|
    assert source =~ ~s|@model Path.join(__DIR__, "crowd.json")|
    assert source =~ "rate: 10.0"
    assert source =~ "arrive at 10.0 a second, 4x the rate recorded."
    assert source =~ "from 30 sessions recorded over 10\n  # minutes, 10% of all of them."
    assert source =~ ~s|Stampede.HTTP.get(@base <> "/posts/\#{value("id")}", cookies: true)|
    assert source =~ "Stampede.HTTP.clear_cookies()"
    assert {:ok, _quoted} = Code.string_to_quoted(source)
  end

  test "finds the model from a scenario written in another directory", %{tmp_dir: dir} do
    model = Path.join([dir, "results", "crowd.json"])
    File.mkdir_p!(Path.dirname(model))
    File.write!(model, JSON.encode!(@model))
    scenario = Path.join([dir, "loadtest", "crowd.exs"])

    capture_io(fn -> Mix.Tasks.Stampede.Gen.Crowd.run([model, "--out", scenario]) end)

    assert File.read!(scenario) =~ ~s|@model Path.join(__DIR__, "../results/crowd.json")|
    assert Path.expand("../results/crowd.json", Path.dirname(scenario)) == model
  end

  test "raises without a model" do
    assert_raise Mix.Error, ~r/Expected the model's file/, fn ->
      Mix.Tasks.Stampede.Gen.Crowd.run([])
    end
  end
end
