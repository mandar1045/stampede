defmodule RoomappWeb.RoomChannel do
  use RoomappWeb, :channel

  @impl true
  def join("room:" <> _room, _payload, socket), do: {:ok, socket}

  @impl true
  def handle_in("shout", payload, socket) do
    broadcast(socket, "shout", payload)
    {:noreply, socket}
  end
end
