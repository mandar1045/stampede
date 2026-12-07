# Checking every message arrived

A chat that answers quickly isn't enough. It also has to deliver: every
message reaches everyone in the room, once, in order, and when a server
restarts, you want to know what people missed while they were away and how
long they were gone.

Stampede checks that for you. A push or cast with `track: true` carries a
small marker, and every VU that gets the message checks it against what it
heard before from the same sender.

## The channel

This is the channel `mix phx.gen.channel Room` writes, joining any room
instead of only the lobby:

```elixir
defmodule MyAppWeb.RoomChannel do
  use MyAppWeb, :channel

  @impl true
  def join("room:" <> _room, _payload, socket), do: {:ok, socket}

  @impl true
  def handle_in("shout", payload, socket) do
    broadcast(socket, "shout", payload)
    {:noreply, socket}
  end
end
```

The marker is a `"_stampede"` key in the payload. A channel that
broadcasts the payload it got, like this one, passes it on. One that builds
a new payload has to copy it over:

```elixir
broadcast(socket, "new_msg", %{body: payload["body"], _stampede: payload["_stampede"]})
```

## The scenario

2,000 users in 20 rooms, each sending a message every 3 to 6 seconds:

```elixir
defmodule MyApp.Load.Chat do
  use Stampede.Scenario

  @impl true
  def options do
    [
      stages: [{[second: 20], 2_000}, {[minute: 2], 2_000}, {[second: 5], 0}],
      thresholds: [
        {"delivery.lost", count: 0},
        {"delivery.latency", p95: 250},
        {"iteration.errors", count: 0}
      ]
    ]
  end

  @impl true
  def run(vu) do
    # 20 rooms of about 100 users each.
    room = "room:#{rem(vu.id, 20)}"
    url = "ws://localhost:4000/socket"

    # Keeps only its own messages to read; the rest are only counted.
    {:ok, socket} = Stampede.Channels.connect(url, keep: &(&1["from"] == vu.id))
    {:ok, _reply} = Stampede.Channels.join(socket, room)

    for _ <- 1..10 do
      Process.sleep(Enum.random(3_000..6_000))
      message = %{from: vu.id, body: "hello"}
      :ok = Stampede.Channels.cast(socket, room, "shout", message, track: true)

      # Seeing its own message come back also notices a dropped connection,
      # and the next iteration connects again.
      {:ok, _} = Stampede.Channels.await(socket, room, "shout", match: &(&1["from"] == vu.id))
    end
  end
end
```

Waiting for its own message matters. `cast/5` doesn't wait for anything, so
a VU that only casts wouldn't notice its connection is gone. Like a real
client, a VU should notice and connect again, and Stampede does that when an
iteration fails.

## A normal run

On my laptop (12 cores), with a fresh `mix phx.new` app on Phoenix 1.8.17
in prod mode, and the app and Stampede on the same machine:

```
  metric               count    rate/s    mean     p50      p90      p95      p99       max
  channel.messages   5638027  38882.68
  delivery.latency   5638027  38882.68  7.53ms  3.33ms  19.35ms  30.65ms  56.97ms  260.50ms
  delivery.received  5638027  38882.68

  delivery
    5,638,027 tracked messages received: 0 lost, 0 missed while disconnected, 0 duplicates, 0 out of order
```

Every one of the 5.6 million messages arrived, and half of them within
3.33ms of being sent.

## When the server restarts

Same run, but 60 seconds in I killed the app with `kill -9` and started it
again 5 seconds later:

```
  metric               count    rate/s    mean     p50      p90      p95      p99       max
  channel.rejoin        1993     13.74   7.61s   6.92s   10.12s   10.33s   10.54s    10.75s
  delivery.missed       7787     53.70
  delivery.received  5188582  35783.08
  ws.disconnects        1993     13.74

  delivery
    5,188,582 tracked messages received: 0 lost, 7,787 missed while disconnected, rejoined in 10.33s at p95, 0 duplicates, 0 out of order
```

  * All 1,993 users who were connected at that moment lost their connection,
    and every one of them came back: 1,993 rejoins.
  * They were gone for 6.92 seconds at the median and 10.33 seconds at p95:
    the 5 seconds the app was down, the time it took to start, and the
    backoff between attempts to connect.
  * 7,787 messages were missed. They were sent by people who were already
    back while others in their room weren't yet.
  * None were lost: everyone who stayed connected got everything.

## LiveView

LiveView events take `track:` too. The marker goes into the event's value,
and the LiveView passes it on to the others, who send it to their clients
with `push_event/3`. Every VU checks the events it gets that way:

```elixir
defmodule MyAppWeb.RoomLive do
  use MyAppWeb, :live_view

  @impl true
  def mount(%{"room" => room}, _session, socket) do
    if connected?(socket), do: Phoenix.PubSub.subscribe(MyApp.PubSub, "room:" <> room)
    {:ok, assign(socket, room: room)}
  end

  @impl true
  def render(assigns), do: ~H"<p>Room {@room}</p>"

  @impl true
  def handle_event("say", params, socket) do
    message = %{body: params["body"], _stampede: params["_stampede"]}
    Phoenix.PubSub.broadcast(MyApp.PubSub, "room:" <> socket.assigns.room, {:said, message})
    {:noreply, socket}
  end

  @impl true
  def handle_info({:said, message}, socket) do
    {:noreply, push_event(socket, "said", message)}
  end
end
```

In the scenario, `track: true` sends one stream per VU. Name the stream
when a VU sends to more than one room, so each counts on its own:

```elixir
{:ok, view} = Stampede.LiveView.connect("http://localhost:4000/rooms/#{room}")
{:ok, _reply} = Stampede.LiveView.click(view, "say", %{"body" => "hello"}, track: true)
```

`submit/4` and `change/4` take it as well. A form carries the marker as
`_stampede[]` fields, so the LiveView gets it as a list of strings, which
counts the same.

## Raw WebSockets

For a server that isn't Phoenix Channels, `Stampede.WebSocket.send/3` sends
a map as JSON, and with `track:` it adds the marker:

```elixir
:ok = Stampede.WebSocket.send(ws, %{type: "say", body: "hello"}, track: "room:#{room}")
```

The server can put the marker anywhere in the JSON it sends on, such as
inside an envelope of its own, `{"type": "said", "data": {..., "_stampede":
[...]}}`. Receivers find it in any text frame, with nothing to set.

When a connection drops, the VU's next one knows what was heard before, so
what was sent meanwhile counts as missed, and the time it took to connect
again is recorded as `ws.reconnect`.

## What each number means

  * `delivery.received`: tracked messages that arrived.
  * `delivery.latency`: from sending to arriving. It's read from the
    clocks of the two machines, so when VUs run on several load machines,
    it's only as close as their clocks are.
  * `delivery.lost`: messages that never arrived while the VU stayed
    connected. On a healthy app this is 0, and a threshold of `count: 0`
    makes sure it stays that way.
  * `delivery.missed`: messages sent while the VU's connection was down, or
    its channel was closed by the server, counted once it's back.
  * `channel.rejoin`: for each dropped connection, the time until the VU
    joined the same topic again. `ws.reconnect` is the same for raw
    WebSockets: the time until the VU's next connection opened.
  * `delivery.duplicates`: messages that arrived more than once.
  * `delivery.reordered`: messages that arrived after a later one from the
    same sender. They no longer count as lost or missed.

## What it can't see

  * A VU that leaves a topic or closes its socket on purpose isn't owed what
    was sent meanwhile, so that's never counted.
  * Messages lost before a VU first hears from a sender, or after it last
    does, such as in the last moments of a run, aren't seen.
  * A tracked push the channel doesn't broadcast, such as one it refuses,
    looks lost to everyone else. Track only events the server always
    broadcasts.
  * A LiveView that joins again, after a dropped connection or a
    navigation, is a new LiveView, so what it missed while it was away
    isn't counted.
