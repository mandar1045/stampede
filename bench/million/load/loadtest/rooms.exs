defmodule Load.Rooms do
  @moduledoc """
  People chatting in rooms of `ROOM_SIZE` (100 by default): each one
  connects, joins its room and stays, saying something every `PAUSE`
  seconds that everyone in the room hears. With `TRACK=1`, every message is
  tracked, and every VU checks it heard each one, once and in order.
  """

  use Stampede.Scenario

  @impl true
  def options do
    Load.options([
      {"channel.join", p95: 1_000},
      {"delivery.lost", count: 0},
      {"iteration.errors", count: 0}
    ])
  end

  @impl true
  def run(vu) do
    # VU ids run 1, 2, 3... across every loader, so this fills each room
    # with ROOM_SIZE people whichever loader they run on. Worked out from
    # VUS instead, it went wrong on the worker loaders, which aren't given
    # VUS: they put everyone in ten rooms of thousands.
    room_size = String.to_integer(System.get_env("ROOM_SIZE", "100"))
    room = "room:#{div(vu.id - 1, room_size)}"
    track = System.get_env("TRACK") == "1"

    {:ok, socket} =
      Stampede.Channels.connect(Load.url("ws", "/socket"),
        transport_opts: Load.transport_opts(vu),
        connect_timeout: 30_000,
        keep: &(&1["from"] == vu.id)
      )

    {:ok, _reply} = Stampede.Channels.join(socket, room, %{}, timeout: 30_000)
    chat(socket, room, vu.id, track)
  end

  # Waiting for its own message to come back is how a VU notices that its
  # connection is gone, as cast/5 doesn't wait for anything.
  defp chat(socket, room, id, track) do
    Load.pause()
    :ok = Stampede.Channels.cast(socket, room, "shout", %{from: id, body: "hi"}, track: track)

    {:ok, _} =
      Stampede.Channels.await(socket, room, "shout", match: &(&1["from"] == id), timeout: 30_000)

    chat(socket, room, id, track)
  end
end
