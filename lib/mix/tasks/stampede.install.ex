defmodule Mix.Tasks.Stampede.Install.Docs do
  @moduledoc false

  def short_doc, do: "Installs Stampede into a project"

  def example, do: "mix igniter.install stampede"

  def long_doc do
    """
    #{short_doc()}, with [Igniter](https://hexdocs.pm/igniter):

        $ #{example()}

    Adds Stampede to the dependencies of the `dev` and `test` environments,
    and creates `loadtest/home.exs`, a scenario that requests the home page of
    your app, to start from. Run it with:

        $ mix stampede.run loadtest/home.exs --dashboard

    `mix stampede.gen.scenario` generates scenarios for Phoenix Channels,
    LiveView and plain WebSockets.

    With `--ci`, it also writes `.github/workflows/load.yml`, which load tests
    every pull request against the branch it goes into, as
    `mix stampede.gen.ci` does:

        $ mix igniter.install stampede --ci
    """
  end
end

if Code.ensure_loaded?(Igniter) do
  defmodule Mix.Tasks.Stampede.Install do
    @shortdoc __MODULE__.Docs.short_doc()
    @moduledoc __MODULE__.Docs.long_doc()

    use Igniter.Mix.Task

    alias Mix.Tasks.Stampede.Gen.Scenario

    @path "loadtest/home.exs"

    # No `only: [:dev, :test]` here, as Igniter 0.9.0 writes it into mix.exs
    # as `only: :dev, :test`, which doesn't compile. dev_and_test/1 sets it.
    @impl Igniter.Mix.Task
    def info(_argv, _composing_task) do
      %Igniter.Mix.Task.Info{
        group: :stampede,
        example: __MODULE__.Docs.example(),
        schema: [ci: :boolean]
      }
    end

    @impl Igniter.Mix.Task
    def igniter(igniter) do
      module = igniter |> Igniter.Project.Module.module_name("Load.Home") |> inspect()

      igniter
      |> dev_and_test()
      |> Igniter.create_new_file(@path, Scenario.scenario(:http, module, @path), on_exists: :skip)
      |> ci(igniter.args.options[:ci])
      |> Igniter.add_notice("""
      Stampede is installed. Run your first load test, and watch it at
      http://127.0.0.1:4040, with:

          mix stampede.run #{@path} --dashboard

      Generate scenarios for channels and LiveViews with
      mix stampede.gen.scenario. The docs are at https://stampede.hexdocs.pm
      """)
    end

    # Stampede is for the dev and test environments. Igniter adds it as
    # `{:stampede, requirement}`, and a dependency declared any other way,
    # such as with a path, is left as it is.
    defp dev_and_test(igniter) do
      with {:ok, declaration} when is_binary(declaration) <-
             Igniter.Project.Deps.get_dep(igniter, :stampede),
           {:ok, {:stampede, requirement}} when is_binary(requirement) <-
             Code.string_to_quoted(declaration) do
        dep = {:stampede, requirement, only: [:dev, :test]}
        Igniter.Project.Deps.add_dep(igniter, dep, yes?: true)
      else
        _other -> igniter
      end
    end

    defp ci(igniter, true) do
      postgres? =
        Enum.any?(Mix.Project.config()[:deps] || [], &(elem(&1, 0) in [:postgrex, :ecto_sql]))

      workflow = Mix.Tasks.Stampede.Gen.Ci.workflow(@path, "mix phx.server", postgres?)
      Igniter.create_new_file(igniter, ".github/workflows/load.yml", workflow, on_exists: :skip)
    end

    defp ci(igniter, _no), do: igniter
  end
else
  defmodule Mix.Tasks.Stampede.Install do
    @shortdoc "#{__MODULE__.Docs.short_doc()} | Install `igniter` to use"
    @moduledoc __MODULE__.Docs.long_doc()

    use Mix.Task

    @impl Mix.Task
    def run(_argv) do
      Mix.shell().error("""
      The task 'stampede.install' requires Igniter. Add Stampede to your
      dependencies by hand instead, as the README shows, or install Igniter:
      https://hexdocs.pm/igniter/readme.html#installation
      """)

      exit({:shutdown, 1})
    end
  end
end
