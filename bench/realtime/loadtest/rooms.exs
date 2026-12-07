defmodule RealtimeBench.Rooms do
  @moduledoc """
  Group chats across the cluster: `VUS` users in rooms of `ROOM`, ramped up
  over 20 seconds and held for `HOLD` seconds. See `RealtimeBench.chat/2`.
  """

  use Stampede.Scenario
  import RealtimeBench, only: [env: 2]

  @impl true
  def options do
    vus = env("VUS", 1_000)

    [
      stages: [{[second: 20], vus}, {[second: env("HOLD", 60)], vus}, {[second: 5], 0}],
      graceful_stop: [second: 10],
      thresholds: [{"iteration.errors", count: 0}]
    ]
  end

  @impl true
  def run(vu), do: RealtimeBench.chat(vu, env("ROOM", 20))
end
