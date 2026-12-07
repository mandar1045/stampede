defmodule Roomapp.Load.Chat do
  use Stampede.Scenario

  # TRACK=0 sends the same messages untracked, to measure what tracking costs.
  @impl true
  def options do
    [
      stages: [{[second: 20], 2_000}, {[minute: 1], 2_000}, {[second: 5], 0}],
      thresholds: [{"iteration.errors", count: 0}]
    ]
  end

  @impl true
  def run(vu) do
    room = "room:#{rem(vu.id, 20)}"
    url = "ws://localhost:4000/socket"
    track = System.get_env("TRACK", "1") == "1"

    {:ok, socket} = Stampede.Channels.connect(url, keep: &(&1["from"] == vu.id))
    {:ok, _reply} = Stampede.Channels.join(socket, room)

    for _ <- 1..10 do
      Process.sleep(Enum.random(3_000..6_000))
      message = %{from: vu.id, body: "hello"}
      :ok = Stampede.Channels.cast(socket, room, "shout", message, track: track)
      {:ok, _} = Stampede.Channels.await(socket, room, "shout", match: &(&1["from"] == vu.id))
    end
  end
end
