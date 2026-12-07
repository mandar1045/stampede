defmodule Mix.Tasks.Stampede.Crowd do
  @shortdoc "Records how an app's real users move through it"

  @moduledoc """
  Records how the users of a running app move through it, and writes a
  model of them, to load test with a crowd like them.

      $ elixir --name loader@127.0.0.1 --cookie secret -S mix stampede.crowd \\
          --probe app@10.0.0.5 --for 30m --sample 10% --out loadtest/crowd.json

  Then write a scenario that walks the model with `mix stampede.gen.crowd`.
  See `Stampede.Crowd` and the "Recording a crowd" guide for what's kept,
  which is the names of routes, events and topics, never the values in them.

  ## Options

    * `--probe` - the app's node, required. The task must run on a named
      node, with the app's cookie
    * `--for` - how long to record, such as `10m` or `1h`, required
    * `--sample` - the share of sessions to follow, such as `10%`, which is
      the default, or `100%`
    * `--idle` - how long a session can go without a step before it's over,
      `30m` by default
    * `--out` - the file to write the model to, `loadtest/crowd.json` by
      default
  """

  use Mix.Task

  @switches [probe: :string, for: :string, sample: :string, idle: :string, out: :string]

  @impl true
  def run(args) do
    {opts, _rest} = OptionParser.parse!(args, strict: @switches)

    node =
      opts[:probe] || Mix.raise("Expected --probe, the app's node, such as --probe app@10.0.0.5")

    duration = opts[:for] || Mix.raise("Expected --for, how long to record, such as --for 10m")
    out = opts[:out] || "loadtest/crowd.json"

    if not Node.alive?() do
      Mix.raise(
        "Expected the task to run on a named node, with the app's cookie, such as: " <>
          "elixir --name loader@127.0.0.1 --cookie secret -S mix stampede.crowd ..."
      )
    end

    Mix.Task.run("app.config")
    {:ok, _apps} = Application.ensure_all_started(:stampede)
    node = String.to_atom(node)
    sample = sample!(opts[:sample] || "10%")

    Mix.shell().info(
      "Recording #{opts[:sample] || "10%"} of the sessions on #{node} for #{duration}"
    )

    progress = fn
      %{events: events, sessions: sessions, active: active} ->
        Mix.shell().info("  #{events} steps, #{sessions} sessions, #{active} going on")

      _no_answer ->
        :ok
    end

    model =
      Stampede.Crowd.record(node,
        for: duration!(duration),
        sample: sample,
        idle: duration!(opts[:idle] || "30m"),
        progress: progress
      )

    File.mkdir_p!(Path.dirname(out))
    File.write!(out, JSON.encode!(model))
    Mix.shell().info(["\n", summary(model), "\nWrote the model to #{out}"])
  end

  defp summary(model) do
    top =
      for next <- Enum.take(model["start"], 5) do
        "    #{String.pad_leading(percent(next["p"]), 4)}  #{next["to"]}\n"
      end

    [
      "#{model["sessions"]} sessions, #{model["events"]} steps, about ",
      "#{Float.round(model["rate"], 2)} sessions starting a second in all\n",
      "  steps per session: #{model["lengths"]["p50"]} at the median, ",
      "#{model["lengths"]["p90"]} at p90\n",
      already_going(model["already_going"]),
      "  following a step costs the app about #{Float.round(model["step_cost_us"], 1)}µs of CPU\n",
      "  where sessions start:\n",
      top
    ]
  end

  defp already_going(count) when is_integer(count) and count > 0 do
    "  left out #{count} more that had started before the recording\n"
  end

  defp already_going(_count), do: []

  defp percent(share), do: "#{round(share * 100)}%"

  defp sample!(sample) do
    case Float.parse(String.trim_trailing(sample, "%")) do
      {value, ""} when value > 0 and value <= 100 -> value / 100
      _other -> Mix.raise("Expected --sample to be a share such as 10%, got: #{sample}")
    end
  end

  defp duration!(duration) do
    case Integer.parse(duration) do
      {value, "ms"} when value > 0 -> value
      {value, "s"} when value > 0 -> to_timeout(second: value)
      {value, "m"} when value > 0 -> to_timeout(minute: value)
      {value, "h"} when value > 0 -> to_timeout(hour: value)
      _other -> Mix.raise("Expected a duration like 30s, 10m or 1h, got: #{duration}")
    end
  end
end
