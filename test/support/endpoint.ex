defmodule Stampede.TestEndpoint do
  use Phoenix.Endpoint, otp_app: :stampede

  @session_options [store: :cookie, key: "_stampede_key", signing_salt: "stampede"]

  socket "/socket", Stampede.TestSocket, websocket: true, longpoll: false

  socket "/live", Phoenix.LiveView.Socket,
    websocket: [connect_info: [session: @session_options]],
    longpoll: false

  plug Plug.Parsers, parsers: [:urlencoded, :json], pass: ["*/*"], json_decoder: JSON
  plug Plug.Session, @session_options
  plug Stampede.TestRouter

  def socket_url do
    {:ok, {_ip, port}} = server_info(:http)
    "ws://127.0.0.1:#{port}/socket"
  end

  def echo_url do
    {:ok, {_ip, port}} = server_info(:http)
    "ws://127.0.0.1:#{port}/api/echo-socket"
  end

  def room_url(room, query \\ []) do
    {:ok, {_ip, port}} = server_info(:http)
    query = URI.encode_query([{"room", room} | query])
    "ws://127.0.0.1:#{port}/api/room-socket?#{query}"
  end

  def page_url(path) do
    {:ok, {_ip, port}} = server_info(:http)
    "http://127.0.0.1:#{port}#{path}"
  end
end

defmodule Stampede.TestSocket do
  use Phoenix.Socket, log: false

  channel "room:*", Stampede.TestChannel
  channel "presence:*", Stampede.TestPresenceChannel

  @impl true
  def connect(%{"token" => "invalid"}, _socket, _connect_info), do: :error
  def connect(_params, socket, _connect_info), do: {:ok, socket}

  @impl true
  def id(_socket), do: nil
end

defmodule Stampede.TestChannel do
  use Phoenix.Channel, log_join: false, log_handle_in: false

  # "lossy" broadcasts skip every n-th tracked message for subscribers that
  # joined with "drop_every", to test the delivery check.
  intercept(["lossy"])

  @impl true
  def join("room:private", _payload, _socket), do: {:error, %{reason: "unauthorized"}}

  def join("room:" <> _name, %{"refuse" => true}, _socket), do: {:error, %{reason: "refused"}}

  def join("room:" <> _name, %{"slow" => ms}, socket) do
    Process.sleep(ms)
    {:ok, socket}
  end

  def join("room:" <> _name, payload, socket) do
    socket = assign(socket, drop_every: payload["drop_every"], slow_leave: payload["slow_leave"])
    {:ok, %{joined: true, echo: payload}, socket}
  end

  # Phoenix replies to a leave before the channel stops, and the channel
  # hears the topic's broadcasts until it has. "slow_leave" makes that last.
  @impl true
  def terminate(_reason, socket) do
    if ms = socket.assigns[:slow_leave], do: Process.sleep(ms)
    :ok
  end

  @impl true
  def handle_out("lossy", payload, socket) do
    %{"_stampede" => [_sender, seq, _sent_at]} = payload
    every = socket.assigns.drop_every

    if every == nil or rem(seq, every) != 0 do
      push(socket, "lossy", payload)
      # Counted on the server, to check the delivery check against.
      :ets.update_counter(:stampede_test_pushes, socket.topic, 1, {socket.topic, 0})
    end

    {:noreply, socket}
  end

  @impl true
  def handle_in("lossy", payload, socket) do
    broadcast!(socket, "lossy", payload)
    {:noreply, socket}
  end

  def handle_in("twice", payload, socket) do
    broadcast!(socket, "shout", payload)
    broadcast!(socket, "shout", payload)
    {:noreply, socket}
  end

  # Ends the connection from the server side, as a crashed node would.
  def handle_in("drop_me", _payload, socket) do
    Process.exit(socket.transport_pid, :kill)
    {:noreply, socket}
  end

  def handle_in("ping", payload, socket), do: {:reply, {:ok, %{pong: payload}}, socket}

  def handle_in("crunch", %{"n" => n}, socket),
    do: {:reply, {:ok, %{sum: Stampede.TestHot.spin(n)}}, socket}

  def handle_in("fail", _payload, socket), do: {:reply, {:error, %{reason: "failed"}}, socket}
  def handle_in("silent", _payload, socket), do: {:noreply, socket}
  def handle_in("crash", _payload, _socket), do: raise("boom")
  def handle_in("close", _payload, socket), do: {:stop, :normal, socket}

  def handle_in("shout", payload, socket) do
    broadcast!(socket, "shout", payload)
    {:noreply, socket}
  end

  def handle_in("bytes", {:binary, data}, socket), do: {:reply, {:ok, {:binary, data}}, socket}

  def handle_in("push_bytes", %{"data" => data}, socket) do
    push(socket, "bytes", {:binary, data})
    {:noreply, socket}
  end

  def handle_in("shout_bytes", %{"data" => data}, socket) do
    broadcast!(socket, "bytes", {:binary, data})
    {:noreply, socket}
  end
end

# A known hot spot: a busy loop in a named function, for the profiler to
# find.
defmodule Stampede.TestHot do
  def spin(n), do: spin(n, 0)

  defp spin(0, acc), do: acc
  defp spin(n, acc), do: spin(n - 1, acc + rem(n, 7))
end

defmodule Stampede.TestPresence do
  use Phoenix.Presence, otp_app: :stampede, pubsub_server: Stampede.TestPubSub
end

# Tracks everyone who joins, as in the Phoenix.Presence docs.
defmodule Stampede.TestPresenceChannel do
  use Phoenix.Channel, log_join: false, log_handle_in: false

  alias Stampede.TestPresence

  @impl true
  def join("presence:" <> _room, %{"name" => name}, socket) do
    send(self(), :after_join)
    {:ok, assign(socket, :name, name)}
  end

  @impl true
  def handle_info(:after_join, socket) do
    {:ok, _ref} = TestPresence.track(socket, socket.assigns.name, %{})
    push(socket, "presence_state", TestPresence.list(socket))
    {:noreply, socket}
  end
end
