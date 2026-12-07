defmodule Roomapp.Load.PubSubKill do
  @moduledoc "200 chat users, with the app's PubSub killed 10 seconds in."
  use Stampede.Scenario

  @impl true
  def options do
    target = String.to_atom(System.get_env("TARGET", "Elixir.Roomapp.PubSub"))

    [
      vus: 200,
      duration: 25_000,
      chaos: [[at: 10_000, kill: target]]
    ]
  end

  @impl true
  def run(vu) do
    room = "room:#{rem(vu.id, 20)}"
    {:ok, socket} = Stampede.Channels.connect("ws://localhost:4000/socket", keep: &(&1["from"] == vu.id))
    {:ok, _reply} = Stampede.Channels.join(socket, room)
    loop(socket, room, vu.id)
  end

  defp loop(socket, room, id) do
    Process.sleep(Enum.random(1_000..2_000))
    :ok = Stampede.Channels.cast(socket, room, "shout", %{from: id, body: "hi"}, track: true)
    {:ok, _} = Stampede.Channels.await(socket, room, "shout", match: &(&1["from"] == id), timeout: 5_000)
    loop(socket, room, id)
  end
end
