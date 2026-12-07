defmodule Mix.Tasks.Stampede.Gen.CiTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  @moduletag :tmp_dir

  test "writes a workflow that load tests pull requests with Stampede's action", %{tmp_dir: dir} do
    out = Path.join(dir, "load.yml")

    output =
      capture_io(fn ->
        Mix.Tasks.Stampede.Gen.Ci.run([
          "loadtest/feed.exs",
          "--out",
          out,
          "--start",
          "mix phx.server"
        ])
      end)

    assert output =~ "Wrote #{out}"
    workflow = File.read!(out)
    assert workflow =~ "on:\n  pull_request:"
    assert workflow =~ "pull-requests: write"
    assert workflow =~ "uses: mandar1045/stampede@v#{Application.spec(:stampede, :vsn)}"
    assert workflow =~ "scenario: loadtest/feed.exs"
    assert workflow =~ "start: mix phx.server"
    # This project has Postgrex, for its tests.
    assert workflow =~ "image: postgres:17"
    assert workflow =~ "setup: mix ecto.create && mix ecto.migrate"
  end

  test "leaves out Postgres for an app without it" do
    workflow = Mix.Tasks.Stampede.Gen.Ci.workflow("loadtest/home.exs", "mix phx.server", false)
    refute workflow =~ "postgres"
    refute workflow =~ "setup:"
    refute workflow =~ "\n\n\n"
  end

  test "raises without a scenario" do
    assert_raise Mix.Error, ~r/Expected a scenario file/, fn ->
      Mix.Tasks.Stampede.Gen.Ci.run([])
    end
  end
end
