defmodule Postapp.Load.Chat do
  use Stampede.Scenario

  @ports [4100, 4101]

  @impl true
  def options do
    [
      vus: 200,
      duration: [second: 110],
      chaos: [
        [at: [second: 20], split: {:"app@127.0.0.1", :"app2@127.0.0.1"}, for: [second: 15]],
        [at: [second: 50], kill: Postapp.PubSub.PIDPartition0, on: :"app@127.0.0.1"],
        [at: [second: 80], kill_node: :"app2@127.0.0.1"]
      ]
    ]
  end

  # Half the users are on each node. When theirs is down, they go to the
  # other one, as a load balancer would send them.
  @impl true
  def run(vu) do
    # Every room has users on both nodes.
    room = "room:#{rem(div(vu.id, 2), 10)}"
    socket = connect(Enum.at(@ports, rem(vu.id, 2)))
    {:ok, _reply} = Stampede.Channels.join(socket, room)
    chat(socket, room)
  end

  defp connect(port) do
    case Stampede.Channels.connect("ws://127.0.0.1:#{port}/socket/websocket") do
      {:ok, socket} ->
        socket

      {:error, _reason} ->
        [other] = @ports -- [port]
        {:ok, socket} = Stampede.Channels.connect("ws://127.0.0.1:#{other}/socket/websocket")
        socket
    end
  end

  defp chat(socket, room) do
    {:ok, _reply} = Stampede.Channels.push(socket, room, "shout", %{body: "hi"}, track: true)
    Process.sleep(1_000)
    chat(socket, room)
  end
end
