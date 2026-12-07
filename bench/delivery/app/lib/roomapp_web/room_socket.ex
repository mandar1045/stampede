defmodule RoomappWeb.RoomSocketPlug do
  @behaviour Plug

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    conn
    |> WebSockAdapter.upgrade(RoomappWeb.RoomSocket, conn.path_params["room"], timeout: 60_000)
    |> Plug.Conn.halt()
  end
end

defmodule RoomappWeb.RoomSocket do
  # A chat room over a plain WebSocket: each JSON message goes to everyone in
  # the room, inside an envelope.
  @behaviour WebSock

  @impl true
  def init(room) do
    Phoenix.PubSub.subscribe(Roomapp.PubSub, "ws:" <> room)
    {:ok, room}
  end

  @impl true
  def handle_in({text, [opcode: :text]}, room) do
    envelope = JSON.encode!(%{type: "said", data: JSON.decode!(text)})
    Phoenix.PubSub.broadcast(Roomapp.PubSub, "ws:" <> room, {:said, envelope})
    {:ok, room}
  end

  @impl true
  def handle_info({:said, envelope}, room), do: {:push, {:text, envelope}, room}
end
