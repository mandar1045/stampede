defmodule PostappWeb.RoomChannel do
  use Phoenix.Channel

  @impl true
  def join("room:" <> _room, _payload, socket), do: {:ok, socket}

  # Everyone in the room gets the message, on whichever node they are.
  @impl true
  def handle_in("shout", payload, socket) do
    broadcast!(socket, "shout", payload)
    {:reply, :ok, socket}
  end
end
