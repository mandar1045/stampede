defmodule MillionWeb.RoomChannel do
  use Phoenix.Channel

  @impl true
  def join("room:" <> _name, _payload, socket), do: {:ok, socket}

  @impl true
  def handle_in("ping", payload, socket), do: {:reply, {:ok, payload}, socket}

  # Sends what it's given to everyone in the room, for the delivery check.
  def handle_in("shout", payload, socket) do
    broadcast(socket, "shout", payload)
    {:noreply, socket}
  end
end
