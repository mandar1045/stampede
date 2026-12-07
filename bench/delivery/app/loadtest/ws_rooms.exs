defmodule Roomapp.Load.WsRooms do
  use Stampede.Scenario

  @impl true
  def options do
    [
      stages: [{[second: 10], 1_000}, {[second: 40], 1_000}, {[second: 5], 0}],
      thresholds: [{"delivery.lost", count: 0}, {"iteration.errors", count: 0}]
    ]
  end

  @impl true
  def run(vu) do
    room = rem(vu.id, 10)
    {:ok, ws} = Stampede.WebSocket.connect("ws://localhost:4000/ws/rooms/#{room}", keep: fn _ -> false end)

    for _ <- 1..10 do
      Process.sleep(Enum.random(2_000..4_000))
      :ok = Stampede.WebSocket.send(ws, %{type: "say", body: "hello"}, track: "room:#{room}")
    end
  end
end
