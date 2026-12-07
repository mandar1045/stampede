defmodule Mix.Tasks.Stampede.Gen.Crowd do
  @shortdoc "Writes a scenario that walks a recorded crowd"

  @moduledoc """
  Writes a scenario that walks a model recorded with `mix stampede.crowd`.

      $ mix stampede.gen.crowd loadtest/crowd.json --base-url http://localhost:4000 --scale 10

  Each iteration of the scenario is one visitor, going from step to step as
  the recorded ones did, with their pauses, and they arrive as often as the
  recorded ones did, times `--scale`. The recording didn't keep the values in
  routes, events and topics, so where a step needs one, the scenario says
  `CHANGE_ME`. See `Stampede.Crowd.to_scenario/4`.

  ## Options

    * `--base-url` - where the app is, `http://localhost:4000` by default
    * `--scale` - how many times the recorded users to send, `1` by default
    * `--module` - the scenario's module, `MyApp.Load.Crowd` by default,
      after the project's app
    * `--out` - the file to write, next to the model by default
  """

  use Mix.Task

  @switches [base_url: :string, scale: :float, module: :string, out: :string]

  @impl true
  def run(args) do
    {opts, files} = OptionParser.parse!(args, strict: @switches)

    model_file =
      case files do
        [file] ->
          file

        _other ->
          Mix.raise(
            "Expected the model's file, such as: mix stampede.gen.crowd loadtest/crowd.json"
          )
      end

    model = model_file |> File.read!() |> JSON.decode!()
    out = opts[:out] || Path.join(Path.dirname(model_file), "crowd.exs")

    relative =
      Path.relative_to(Path.expand(model_file), Path.dirname(Path.expand(out)), force: true)

    scale = opts[:scale] || 1
    scale = if scale == trunc(scale), do: trunc(scale), else: scale

    source =
      Stampede.Crowd.to_scenario(model, opts[:module] || default_module(), relative,
        base_url: opts[:base_url] || "http://localhost:4000",
        scale: scale
      )

    if File.exists?(out) and not Mix.shell().yes?("#{out} exists. Overwrite it?") do
      Mix.raise("Didn't write #{out}")
    end

    File.mkdir_p!(Path.dirname(out))
    File.write!(out, source)

    Mix.shell().info(
      "Wrote #{out}. Put real values where it says CHANGE_ME, then run it with:\n\n    mix stampede.run #{out}\n"
    )
  end

  defp default_module do
    app = Mix.Project.config()[:app] || :my_app
    Macro.camelize(Atom.to_string(app)) <> ".Load.Crowd"
  end
end
