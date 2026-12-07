defmodule RealtimeBench.Chaos do
  @moduledoc """
  400 users in rooms of 20, half on each node, while the cluster is hurt:
  the nodes split for 15 seconds, then 20 channel processes are killed on
  each node, then one of Realtime's PubSub partitions on rtA.
  """

  use Stampede.Scenario

  @a :"rtA@127.0.0.1"
  @b :"rtB@127.0.0.1"

  @impl true
  def options do
    [
      vus: 400,
      duration: [second: 110],
      graceful_stop: [second: 10],
      chaos: [
        [at: [second: 25], split: {@a, @b}, for: [second: 15]],
        [at: [second: 60], kill_kind: "RealtimeWeb.RealtimeChannel.join/3", count: 20],
        [at: [second: 85], kill: Realtime.PubSub.PIDPartition0, on: @a]
      ]
    ]
  end

  @impl true
  def run(vu), do: RealtimeBench.chat(vu, 20)
end
