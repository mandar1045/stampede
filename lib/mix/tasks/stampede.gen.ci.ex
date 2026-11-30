defmodule Mix.Tasks.Stampede.Gen.Ci do
  @shortdoc "Writes a GitHub Actions workflow that load tests pull requests"

  @moduledoc """
  Writes a GitHub Actions workflow that load tests every pull request, and
  the branch it goes into, with Stampede's action, and comments with what got
  slower.

      $ mix stampede.gen.ci loadtest/home.exs

  It writes `.github/workflows/load.yml`. When the project uses Ecto with
  Postgres, the workflow starts a Postgres for it, and migrates. See the
  "Load tests in CI" guide.

  ## Options

    * `--start` - the command that starts the app, `mix phx.server` by
      default
    * `--out` - the workflow's file, `.github/workflows/load.yml` by default
  """

  use Mix.Task

  @switches [start: :string, out: :string]

  @impl true
  def run(args) do
    {opts, files} = OptionParser.parse!(args, strict: @switches)

    scenario =
      case files do
        [scenario] ->
          scenario

        _other ->
          Mix.raise("Expected a scenario file, such as: mix stampede.gen.ci loadtest/home.exs")
      end

    out = opts[:out] || ".github/workflows/load.yml"

    if File.exists?(out) and not Mix.shell().yes?("#{out} exists. Overwrite it?") do
      Mix.raise("Didn't write #{out}")
    end

    File.mkdir_p!(Path.dirname(out))
    File.write!(out, workflow(scenario, opts[:start] || "mix phx.server", postgres?()))

    Mix.shell().info("""
    Wrote #{out}. Every pull request is now load tested, and so is the branch
    it goes into, in the same job, and the job fails when a timing gets more
    than 20% slower in every run.
    """)
  end

  @doc false
  def workflow(scenario, start, postgres?) do
    service =
      if postgres? do
        """

            services:
              postgres:
                image: postgres:17
                env:
                  POSTGRES_PASSWORD: postgres
                ports: ["5432:5432"]
                options: >-
                  --health-cmd pg_isready --health-interval 5s
                  --health-timeout 5s --health-retries 10
        """
      else
        ""
      end

    setup = if postgres?, do: "\n          setup: mix ecto.create && mix ecto.migrate", else: ""

    """
    name: Load test

    on:
      pull_request:

    jobs:
      load:
        runs-on: ubuntu-24.04

        # To comment on the pull request with what changed.
        permissions:
          contents: read
          pull-requests: write
    #{service}
        steps:
          - uses: actions/checkout@v5
            with:
              # Both branches are load tested, one after the other.
              fetch-depth: 0

          - uses: erlef/setup-beam@v1
            with:
              elixir-version: "#{elixir_version()}"
              otp-version: "#{System.otp_release()}"

          - uses: mandar1045/stampede@v#{stampede_version()}
            with:
              scenario: #{scenario}#{setup}
              start: #{start}
    """
    |> String.replace("\n\n\n", "\n\n")
  end

  defp elixir_version do
    {:ok, version} = Version.parse(System.version())
    "#{version.major}.#{version.minor}"
  end

  defp stampede_version do
    Application.load(:stampede)
    to_string(Application.spec(:stampede, :vsn))
  end

  defp postgres? do
    deps = Mix.Project.config()[:deps] || []
    Enum.any?(deps, &(elem(&1, 0) in [:postgrex, :ecto_sql]))
  end
end
