defmodule Mix.Tasks.Stampede.InstallTest do
  use ExUnit.Case, async: true

  import Igniter.Test

  test "creates a scenario to start from, named after the project" do
    test_project()
    |> Igniter.compose_task("stampede.install", [])
    |> assert_creates("loadtest/home.exs", fn contents ->
      assert contents =~ "defmodule Test.Load.Home do"
      assert contents =~ ~s{Stampede.HTTP.get("http://localhost:4000/")}
    end)
    |> assert_has_notice(&(&1 =~ "mix stampede.run loadtest/home.exs --dashboard"))
  end

  test "adds Stampede to the dev and test environments only" do
    igniter =
      test_project(files: %{"mix.exs" => mix_exs(~s({:stampede, "~> 1.5"}))})
      |> Igniter.compose_task("stampede.install", [])

    assert mix_exs_of(igniter) =~ ~s({:stampede, "~> 1.5", only: [:dev, :test]})
  end

  test "leaves Stampede as it is when it's declared another way" do
    igniter =
      test_project(files: %{"mix.exs" => mix_exs(~s({:stampede, path: "../stampede"}))})
      |> Igniter.compose_task("stampede.install", [])

    assert mix_exs_of(igniter) =~ ~s({:stampede, path: "../stampede"})
    refute mix_exs_of(igniter) =~ "only:"
  end

  defp mix_exs(dep) do
    """
    defmodule Test.MixProject do
      use Mix.Project

      def project do
        [app: :test, version: "0.1.0", deps: deps()]
      end

      defp deps do
        [
          #{dep}
        ]
      end
    end
    """
  end

  defp mix_exs_of(igniter) do
    igniter.rewrite |> Rewrite.source!("mix.exs") |> Rewrite.Source.get(:content)
  end

  test "keeps a scenario that already exists" do
    test_project(files: %{"loadtest/home.exs" => "# mine\n"})
    |> Igniter.compose_task("stampede.install", [])
    |> assert_unchanged("loadtest/home.exs")
  end

  test "with --ci, also writes a workflow that load tests pull requests" do
    test_project()
    |> Igniter.compose_task("stampede.install", ["--ci"])
    |> assert_creates("loadtest/home.exs")
    |> assert_creates(".github/workflows/load.yml", fn contents ->
      assert contents =~ "uses: mandar1045/stampede@v"
      assert contents =~ "scenario: loadtest/home.exs"
      assert contents =~ "fetch-depth: 0"
    end)
  end
end
