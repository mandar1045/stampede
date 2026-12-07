defmodule Stampede.WebSocket do
  @moduledoc """
  A WebSocket client for load tests, for servers that do not use Phoenix
  Channels.

      {:ok, ws} = Stampede.WebSocket.connect("ws://localhost:4000/ws")
      :ok = Stampede.WebSocket.send(ws, JSON.encode!(%{subscribe: "prices"}))
      {:ok, {:text, text}} = Stampede.WebSocket.await(ws)

  Each connection is a process linked to the caller. It answers the server's
  pings and keeps the last 1,000 frames sent by the server until they are
  read with `await/2`, even after the server closed the connection.

  To time a message and its answer, wrap them in `Stampede.measure/2`:

      Stampede.measure("ws.echo", fn ->
        :ok = Stampede.WebSocket.send(ws, "ping")
        {:ok, _frame} = Stampede.WebSocket.await(ws, match: &(&1 == {:text, "pong"}))
      end)

  ## Metrics

  Inside a run, connections record:

    * `"ws.connect"` and `"ws.connect.errors"`
    * `"ws.disconnects"` - connections closed by the server or the network
    * `"ws.messages"` - text and binary frames received
    * `"ws.messages.sent"` - text and binary frames sent
    * `"ws.messages.dropped"` - frames dropped because the connection
      already held 1,000 unread ones
    * `"ws.reconnect"` - for a VU whose connection dropped while it was
      sending or hearing tracked messages, the time until its next
      connection opened

  ## Delivery check

  Maps sent with `track: true`, or `track: "room:1"` to name a stream, go
  out as JSON with a marker under `"_stampede"`:

      :ok = Stampede.WebSocket.send(ws, %{type: "say", body: "hi"}, track: "room:1")

  A server that passes the marker on, anywhere in the JSON it sends to other
  clients, lets every VU that gets the message check that it arrived, once
  and in order. They record the `"delivery.*"` metrics listed in
  `Stampede.Channels`, with nothing to set on the receiving side. Only text
  frames that contain `"_stampede"` are looked at.

  Each named stream counts its own messages, so name one per room when a VU
  sends to more than one. When a connection drops, the VU's next one, in the
  same or a later iteration, knows what was heard before, so the messages
  sent while it was away count as `"delivery.missed"`. A connection closed
  on purpose starts afresh.
  """

  import Kernel, except: [send: 2]

  alias Stampede.{Delivery, Metrics}
  alias Stampede.WebSocket.Client

  @type t :: pid()
  @type frame :: {:text, String.t()} | {:binary, binary()}

  @sockets_key {__MODULE__, :sockets}

  @doc """
  Connects to the WebSocket at `url`, a `ws://` or `wss://` URL.

  ## Options

    * `:headers` - extra headers for the upgrade request, such as
      `{"sec-websocket-protocol", "graphql-transport-ws"}`
    * `:connect_timeout` - how long to wait for the connection, in
      milliseconds. Defaults to `10_000`.
    * `:keep` - a function that gets each frame and returns whether to keep
      it for `await/2`. Other frames are only counted, which suits a VU that
      hears far more than it reads. By default, the last 1,000 frames are
      kept, whatever they are.
    * `:transport_opts` - options for `:gen_tcp` or `:ssl`, given to
      `Mint.HTTP.connect/4`

  Returns `{:error, reason}` when the connection fails, such as a
  `Mint.TransportError` when nothing is listening, or a
  `Mint.WebSocket.UpgradeFailureError` when the server refuses the upgrade.
  """
  @spec connect(String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def connect(url, opts \\ []) when is_binary(url) do
    opts =
      Keyword.validate!(opts, headers: [], connect_timeout: 10_000, keep: nil, transport_opts: [])

    uri = URI.parse(url)

    if uri.scheme not in ["ws", "wss"] or is_nil(uri.host) do
      raise ArgumentError, "expected a ws:// or wss:// URL, got: #{inspect(url)}"
    end

    path = if uri.query, do: "#{uri.path || "/"}?#{uri.query}", else: uri.path || "/"

    handover = if Metrics.current(), do: Delivery.take_handover(:ws)

    case Client.start_link(uri, path, Keyword.put(opts, :handover, handover)) do
      {:ok, ws} ->
        if Metrics.current(), do: Process.put(@sockets_key, [ws | Process.get(@sockets_key, [])])
        {:ok, ws}

      {:error, reason} ->
        if handover, do: Delivery.hand_over(self(), :ws, handover)
        {:error, reason}
    end
  end

  @doc """
  Sends `frame` to the server: `{:text, text}`, `{:binary, data}`, a
  string, sent as text, or a map, sent as JSON text.

  Returns `{:error, {:closed, reason}}` when the connection is closed.

  ## Options

    * `:track` - `true`, or the name of a stream, such as `"room:1"`, to
      mark a map payload so that every VU that gets it checks it arrived,
      once and in order. See "Delivery check" in the module docs. Defaults
      to `false`.
  """
  @spec send(t(), frame() | String.t() | map(), keyword()) :: :ok | {:error, term()}
  def send(ws, frame, opts \\ []) do
    opts = Keyword.validate!(opts, track: false)

    case {frame, opts[:track]} do
      {frame, false} ->
        Client.request(ws, {:send, frame!(frame), false})

      {frame, true} when is_map(frame) ->
        Client.request(ws, {:send, frame, "default"})

      {frame, stream} when is_map(frame) and is_binary(stream) ->
        Client.request(ws, {:send, frame, stream})

      {frame, track} when is_boolean(track) or is_binary(track) ->
        raise ArgumentError,
              "track needs a map payload, to carry the \"_stampede\" marker, got: #{inspect(frame)}"

      {_frame, track} ->
        raise ArgumentError, "expected :track to be a boolean or a string, got: #{inspect(track)}"
    end
  end

  defp frame!(text) when is_binary(text), do: {:text, text}
  defp frame!(map) when is_map(map), do: {:text, JSON.encode!(map)}
  defp frame!({type, data} = frame) when type in [:text, :binary] and is_binary(data), do: frame

  defp frame!(other) do
    raise ArgumentError,
          "expected {:text, text}, {:binary, data}, a string or a map, got: #{inspect(other)}"
  end

  @doc """
  Waits until the server sends a text or binary frame, and returns it.

  Frames that arrived before the call are looked at first, oldest first.
  Returns `{:error, :timeout}` if none arrives in time, or
  `{:error, {:closed, reason}}` when the connection closed and no frame is
  left to read.

  The last argument is a timeout in milliseconds, or a list of options:

    * `:timeout` - how long to wait, in milliseconds. Defaults to `5_000`.
    * `:match` - a function that gets each frame and returns whether it is
      the one to wait for. Frames that do not match are kept for later:

          Stampede.WebSocket.await(ws, match: &match?({:text, "ack:" <> _}, &1))
  """
  @spec await(t(), timeout() | keyword()) :: {:ok, frame()} | {:error, term()}
  def await(ws, timeout_or_opts \\ [])

  def await(ws, timeout) when is_integer(timeout) or timeout == :infinity do
    await(ws, timeout: timeout)
  end

  def await(ws, opts) when is_list(opts) do
    opts = Keyword.validate!(opts, timeout: 5_000, match: nil)
    Client.request(ws, {:await, opts[:match], opts[:timeout]})
  end

  @doc """
  Closes the connection and waits for its process to stop.
  """
  @spec close(t()) :: :ok
  def close(ws) do
    ref = Process.monitor(ws)
    Client.request(ws, :close)

    receive do
      {:DOWN, ^ref, :process, ^ws, _reason} -> :ok
    end
  end

  @doc false
  def close_all do
    for ws <- Process.delete(@sockets_key) || [], do: close(ws)
    :ok
  end
end
