defmodule RoomappWeb.RoomLive do
  use RoomappWeb, :live_view

  @impl true
  def mount(%{"room" => room}, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(Roomapp.PubSub, "room:" <> room)
    {:ok, assign(socket, room: room)}
  end

  @impl true
  def render(assigns), do: ~H"<p>Room {@room}</p>"

  @impl true
  def handle_event("say", params, socket) do
    message = %{body: params["body"], _stampede: params["_stampede"]}
    Phoenix.PubSub.broadcast(Roomapp.PubSub, "room:" <> socket.assigns.room, {:said, message})
    {:noreply, socket}
  end

  @impl true
  def handle_info({:said, message}, socket) do
    {:noreply, push_event(socket, "said", message)}
  end
end
