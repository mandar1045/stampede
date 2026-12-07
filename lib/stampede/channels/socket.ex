defmodule Stampede.Channels.Socket do
  @moduledoc false

  use GenServer

  alias Stampede.Channels.Message
  alias Stampede.{Delivery, Metrics}
  alias Stampede.WebSocket.Connection

  @inbox_limit 1_000

  # A socket that only sends heartbeats spends most of its time waiting, so
  # it hibernates to keep the memory of many idle connections down.
  @hibernate_after 5_000

  defstruct [
    :conn,
    :ref,
    :websocket,
    :serializer,
    :metrics,
    :heartbeat_interval,
    :heartbeat_ref,
    :keep,
    :owner,
    :sender,
    next_ref: 0,
    joins: %{},
    pending: %{},
    waiters: [],
    inbox: :queue.new(),
    inbox_size: 0,
    # Tracked messages heard on each joined topic, by sender, and those of
    # topics lost with a dropped connection or channel, with when, until the
    # topic is joined again.
    heard: %{},
    parked: %{},
    # Topics the server crashed or closed, with which, until joined again.
    ended: %{},
    # Topics left on purpose, until joined again. The server can still send
    # their messages for a moment, even after its reply to the leave.
    left: %{}
  ]

  def start_link(uri, path, serializer, opts) do
    GenServer.start_link(__MODULE__, {uri, path, serializer, opts, Metrics.current(), self()},
      hibernate_after: @hibernate_after
    )
  end

  def request(socket, request) do
    case GenServer.call(socket, request, :infinity) do
      {:raise, exception} -> raise exception
      reply -> reply
    end
  catch
    :exit, _reason -> {:error, :closed}
  end

  @impl true
  def init({uri, path, serializer, opts, metrics, owner}) do
    started_at = System.monotonic_time()

    case Connection.connect(uri, path, opts) do
      {:ok, conn, ref, websocket, frames} ->
        Metrics.record_since(metrics, "ws.connect", started_at)

        state = %__MODULE__{
          conn: conn,
          ref: ref,
          websocket: websocket,
          serializer: serializer,
          metrics: metrics,
          heartbeat_interval: opts[:heartbeat_interval],
          keep: opts[:keep],
          owner: owner
        }

        state =
          case opts[:handover] do
            nil -> %{state | sender: Delivery.new_sender()}
            handover -> %{state | sender: handover.sender, parked: handover.parked}
          end

        case handle_frames(frames, state) do
          {:ok, state} -> {:ok, schedule_heartbeat(state)}
          {:error, _state, reason} -> {:error, reason}
        end

      {:error, reason} ->
        Metrics.increment(metrics, "ws.connect.errors")
        {:error, reason}
    end
  end

  @impl true
  def handle_call({:join, topic, payload, opts}, from, state) do
    {ref, state} = next_ref(state)
    message = %Message{join_ref: ref, ref: ref, topic: topic, event: "phx_join", payload: payload}

    # The topic's messages may arrive before the join's reply, so what was
    # heard before a drop is back in place before the join goes out.
    {dropped_at, state} =
      case Map.pop(state.parked, topic) do
        {nil, _parked} ->
          {nil, state}

        {{heard, dropped_at}, parked} ->
          {dropped_at, %{state | heard: Map.put(state.heard, topic, heard), parked: parked}}
      end

    state = %{state | left: Map.delete(state.left, topic)}

    send_request(state, message, from, :join, Keyword.put(opts, :dropped_at, dropped_at))
  end

  def handle_call({:push, topic, event, payload, opts}, from, state) do
    {ref, state} = next_ref(state)
    {payload, sender} = stamp(state, topic, payload, opts[:track])

    message = %Message{
      join_ref: state.joins[topic],
      ref: ref,
      topic: topic,
      event: event,
      payload: payload
    }

    send_request(state, message, from, :push, Keyword.put(opts, :sender, sender))
  end

  def handle_call({:leave, topic, opts}, from, state) do
    {ref, state} = next_ref(state)
    # A VU that leaves on purpose isn't owed the topic's messages any more.
    state = %{
      state
      | heard: Map.delete(state.heard, topic),
        parked: Map.delete(state.parked, topic),
        left: Map.put(state.left, topic, true)
    }

    message = %Message{
      join_ref: state.joins[topic],
      ref: ref,
      topic: topic,
      event: "phx_leave",
      payload: %{}
    }

    send_request(state, message, from, :leave, opts)
  end

  def handle_call({:await, topic, event, match, timeout}, from, state) do
    case take_message(state, topic, event, match) do
      {:ok, message, state} ->
        {:reply, {:ok, message.payload}, state}

      :error when is_map_key(state.ended, topic) ->
        {:reply, {:error, state.ended[topic]}, state}

      :error ->
        timer = start_timer({:await_timeout, from}, timeout)
        {:noreply, %{state | waiters: state.waiters ++ [{from, topic, event, match, timer}]}}
    end
  end

  def handle_call(:close, _from, state) do
    # Topics still waiting to be joined again after a drop are still owed,
    # such as when the rejoin failed and the iteration gave up: the VU's next
    # socket picks them up. The topics it's in, it leaves on purpose.
    if state.metrics && map_size(state.parked) > 0 do
      Delivery.hand_over(state.owner, :channels, %{sender: state.sender, parked: state.parked})
    end

    _ = send_frame(state, {:close, 1000, ""})
    Mint.HTTP.close(state.conn)
    {:stop, :normal, :ok, state}
  end

  def handle_call({:cast, topic, event, payload, opts}, from, state) do
    {ref, state} = next_ref(state)
    {payload, sender} = stamp(state, topic, payload, opts[:track])

    message = %Message{
      join_ref: state.joins[topic],
      ref: ref,
      topic: topic,
      event: event,
      payload: payload
    }

    case send_message(state, message) do
      {:ok, state} ->
        {:reply, :ok, %{state | sender: sender}}

      {:error, state, reason} ->
        GenServer.reply(from, :ok)
        disconnect(state, reason)

      {:raise, exception} ->
        {:reply, {:raise, exception}, state}
    end
  end

  @impl true
  def handle_info({:reply_timeout, ref}, state) do
    case Map.pop(state.pending, ref) do
      {nil, _pending} ->
        {:noreply, state}

      {request, pending} ->
        count_error(state, request.metric)
        GenServer.reply(request.from, {:error, :timeout})
        {:noreply, rejoin_failed(%{state | pending: pending}, request)}
    end
  end

  def handle_info({:await_timeout, from}, state) do
    case List.keytake(state.waiters, from, 0) do
      {_waiter, waiters} ->
        GenServer.reply(from, {:error, :timeout})
        {:noreply, %{state | waiters: waiters}}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(:heartbeat, %{heartbeat_ref: nil} = state) do
    {ref, state} = next_ref(state)
    message = %Message{ref: ref, topic: "phoenix", event: "heartbeat", payload: %{}}

    case send_message(state, message) do
      {:ok, state} -> {:noreply, schedule_heartbeat(%{state | heartbeat_ref: ref})}
      {:error, state, reason} -> disconnect(state, reason)
      {:raise, exception} -> raise exception
    end
  end

  def handle_info(:heartbeat, state) do
    disconnect(state, :heartbeat_timeout)
  end

  def handle_info(message, state) do
    case Connection.stream(state.conn, state.ref, state.websocket, message) do
      {:ok, conn, websocket, frames} ->
        case handle_frames(frames, %{state | conn: conn, websocket: websocket}) do
          {:ok, state} -> {:noreply, state}
          {:error, state, reason} -> disconnect(state, reason)
        end

      {:error, conn, websocket, reason} ->
        disconnect(%{state | conn: conn, websocket: websocket}, reason)

      :unknown ->
        {:noreply, state}
    end
  end

  defp handle_frames([{type, _data} = frame | frames], state) when type in [:text, :binary] do
    case state.serializer.decode(frame) do
      {:ok, message} -> handle_frames(frames, handle_message(message, state))
      :error -> handle_frames(frames, state)
    end
  end

  defp handle_frames([{:ping, data} | frames], state) do
    with {:ok, state} <- send_frame(state, {:pong, data}) do
      handle_frames(frames, state)
    end
  end

  defp handle_frames([{:close, code, reason} | _frames], state) do
    {:error, state, {:remote_close, code, reason}}
  end

  defp handle_frames([{:error, reason} | _frames], state), do: {:error, state, reason}
  defp handle_frames([_frame | frames], state), do: handle_frames(frames, state)
  defp handle_frames([], state), do: {:ok, state}

  defp handle_message(%Message{event: "phx_reply", ref: ref} = message, state) do
    state = track_live_events(message, state)

    case Map.pop(state.pending, ref) do
      {nil, _pending} ->
        if ref == state.heartbeat_ref, do: %{state | heartbeat_ref: nil}, else: state

      {request, pending} ->
        resolve(request, message.payload, %{state | pending: pending})
    end
  end

  # Phoenix does not reply to pushes that were in flight when a channel
  # crashed or closed, so they end now instead of waiting for their timeout.
  # A close also ends a leave, since LiveView sends it before the leave's
  # reply. Both messages carry the join ref of their channel as `ref`.
  defp handle_message(%Message{event: event, topic: topic, ref: join_ref}, state)
       when event in ["phx_error", "phx_close"] and is_binary(join_ref) do
    {ended, pending} =
      Map.split_with(state.pending, fn {_ref, request} -> request.join_ref == join_ref end)

    state =
      Enum.reduce(ended, state, fn {_ref, request}, state ->
        cancel_timer(request.timer)

        case {event, request.kind} do
          {"phx_close", :leave} ->
            record_time(state, request.metric, request.started_at)
            GenServer.reply(request.from, {:ok, %{}})
            state

          {"phx_close", _kind} ->
            count_error(state, request.metric)
            GenServer.reply(request.from, {:error, :channel_closed})
            rejoin_failed(state, request)

          {"phx_error", _kind} ->
            count_error(state, request.metric)
            GenServer.reply(request.from, {:error, :channel_crashed})
            rejoin_failed(state, request)
        end
      end)

    cond do
      state.joins[topic] != join_ref ->
        %{state | pending: pending}

      # The close of a topic left on purpose, which LiveView sends.
      is_map_key(state.left, topic) ->
        %{state | pending: pending, joins: Map.delete(state.joins, topic)}

      # Nothing more comes on the topic until it's joined again, so whoever
      # waits for it hears so now, as when the connection drops.
      true ->
        reason = if event == "phx_error", do: :channel_crashed, else: :channel_closed
        state = end_waiters(%{state | ended: Map.put(state.ended, topic, reason)}, topic, reason)
        park(%{state | pending: pending, joins: Map.delete(state.joins, topic)}, [topic])
    end
  end

  defp handle_message(message, state) do
    Metrics.increment(state.metrics, "channel.messages")
    deliver(message, track_delivery(message, state))
  end

  defp end_waiters(state, topic, reason) do
    {ended, waiters} = Enum.split_with(state.waiters, &(elem(&1, 1) == topic))

    for {from, _topic, _event, _match, timer} <- ended do
      cancel_timer(timer)
      GenServer.reply(from, {:error, reason})
    end

    %{state | waiters: waiters}
  end

  defp track_delivery(_message, %{metrics: nil} = state), do: state

  defp track_delivery(%Message{topic: topic, payload: payload} = message, state) do
    case Delivery.marker(payload) do
      {:ok, sender, seq, sent_at} -> observe(state, topic, sender, seq, sent_at)
      :error -> track_live_events(message, state)
    end
  end

  # What a LiveView sent with push_event/3 comes in its diffs, and in the
  # replies to its events, as `[event, payload]` pairs under "e".
  defp track_live_events(_message, %{metrics: nil} = state), do: state

  defp track_live_events(%Message{topic: "lv:" <> _ = topic} = message, state) do
    events =
      case message do
        %Message{event: "diff", payload: %{"e" => events}} ->
          events

        %Message{event: "phx_reply", payload: %{"response" => %{"diff" => %{"e" => events}}}} ->
          events

        _message ->
          []
      end

    Enum.reduce(events, state, fn
      [_event, payload], state ->
        case Delivery.marker(payload) do
          {:ok, sender, seq, sent_at} -> observe(state, topic, sender, seq, sent_at)
          :error -> state
        end

      _event, state ->
        state
    end)
  end

  defp track_live_events(_message, state), do: state

  # A topic left on purpose isn't owed its messages, so one that still comes
  # isn't counted, and isn't the start of what the next join is owed.
  defp observe(state, topic, _sender, _seq, _sent_at) when is_map_key(state.left, topic),
    do: state

  defp observe(state, topic, sender, seq, sent_at) do
    Delivery.sweep_fully()
    by_sender = Map.get(state.heard, topic, %{})
    {heard, counts} = Delivery.observe(by_sender[sender], seq)

    for {name, amount} <- counts, do: Metrics.increment(state.metrics, name, amount)

    if not List.keymember?(counts, "delivery.duplicates", 0) do
      Metrics.record(state.metrics, "delivery.latency", Delivery.latency(sent_at))
    end

    %{state | heard: Map.put(state.heard, topic, Map.put(by_sender, sender, heard))}
  end

  defp stamp(state, topic, payload, true) do
    Delivery.sweep_fully()
    Delivery.stamp(state.sender, topic, payload)
  end

  defp stamp(state, _topic, %{"value" => value} = payload, {:live, stream}) do
    Delivery.sweep_fully()
    {value, sender} = Delivery.stamp_stream(state.sender, stream, value)
    {%{payload | "value" => value}, sender}
  end

  defp stamp(state, _topic, payload, _track), do: {payload, state.sender}

  # Topics lost to a dropped connection, or closed by the server, keep what
  # was heard on them, so that the next join sees what went missing.
  # A joined topic that heard nothing yet is parked too, so its rejoin is
  # still timed.
  defp park(state, topics, dropped_at \\ %{}) do
    now = System.monotonic_time()

    parked =
      Enum.reduce(topics, state.parked, fn topic, parked ->
        by_sender = Map.get(state.heard, topic, %{})
        at = Map.get(dropped_at, topic, now)
        Map.put(parked, topic, {Delivery.resume(by_sender), at})
      end)

    %{state | heard: Map.drop(state.heard, topics), parked: parked}
  end

  defp hand_over(%{metrics: nil}), do: :ok

  defp hand_over(state) do
    # A rejoin still waiting for its reply keeps the time of the first drop.
    dropped_at =
      for {_ref, %{kind: :join, dropped_at: at} = request} <- state.pending,
          at != nil,
          into: %{},
          do: {request.topic, at}

    topics =
      (Map.keys(state.heard) ++ Map.keys(state.joins) ++ Map.keys(dropped_at))
      |> Enum.uniq()
      |> Enum.reject(&is_map_key(state.left, &1))

    %{parked: parked} = park(state, topics, dropped_at)

    if map_size(parked) > 0 or map_size(state.sender.seqs) > 0 or
         map_size(state.sender.streams) > 0 do
      Delivery.hand_over(state.owner, :channels, %{sender: state.sender, parked: parked})
    end

    :ok
  end

  defp send_request(state, message, from, kind, opts) do
    started_at = System.monotonic_time()

    case send_message(state, message) do
      {:ok, state} ->
        request = %{
          kind: kind,
          topic: message.topic,
          ref: message.ref,
          join_ref: message.join_ref,
          from: from,
          metric: opts[:metric],
          dropped_at: opts[:dropped_at],
          started_at: started_at,
          timer: start_timer({:reply_timeout, message.ref}, opts[:timeout])
        }

        state = %{state | sender: Keyword.get(opts, :sender, state.sender)}
        {:noreply, %{state | pending: Map.put(state.pending, message.ref, request)}}

      {:error, state, reason} ->
        count_error(state, opts[:metric])
        GenServer.reply(from, {:error, {:closed, reason}})
        request = %{kind: kind, topic: message.topic, dropped_at: opts[:dropped_at]}
        disconnect(rejoin_failed(state, request), reason)

      {:raise, exception} ->
        {:reply, {:raise, exception}, state}
    end
  end

  defp resolve(request, payload, state) do
    cancel_timer(request.timer)
    result = reply_result(payload)

    case result do
      {:ok, _response} -> record_time(state, request.metric, request.started_at)
      {:error, _response} -> count_error(state, request.metric)
    end

    GenServer.reply(request.from, result)
    track_join(state, request, result)
  end

  defp reply_result(%{"status" => "ok", "response" => response}), do: {:ok, response}
  defp reply_result(%{"response" => response}), do: {:error, response}
  defp reply_result(payload), do: {:error, payload}

  defp track_join(state, %{kind: :join, topic: topic, ref: ref} = request, {:ok, _response}) do
    if request.dropped_at, do: record_time(state, "channel.rejoin", request.dropped_at)
    %{state | joins: Map.put(state.joins, topic, ref), ended: Map.delete(state.ended, topic)}
  end

  defp track_join(state, %{kind: kind, topic: topic} = request, _result)
       when kind in [:join, :leave] do
    rejoin_failed(%{state | joins: Map.delete(state.joins, topic)}, request)
  end

  defp track_join(state, _request, _result), do: state

  # A rejoin that failed, however it did, is still owed, with the time of the
  # first drop, until a join of the topic works.
  defp rejoin_failed(state, %{kind: :join, topic: topic, dropped_at: dropped_at})
       when dropped_at != nil do
    {by_sender, heard} = Map.pop(state.heard, topic, %{})
    %{state | heard: heard, parked: Map.put(state.parked, topic, {by_sender, dropped_at})}
  end

  defp rejoin_failed(state, _request), do: state

  defp deliver(message, state) do
    case Enum.split_while(state.waiters, &(not waiting_for?(&1, message))) do
      {before, [{from, _topic, _event, _match, timer} | rest]} ->
        cancel_timer(timer)
        GenServer.reply(from, {:ok, message.payload})
        %{state | waiters: before ++ rest}

      {_waiters, []} ->
        enqueue(state, message)
    end
  end

  defp waiting_for?({_from, topic, event, match, _timer}, message) do
    match?(%Message{topic: ^topic, event: ^event}, message) and matches?(match, message.payload)
  end

  # A match function that raises is treated as no match, rather than taking
  # the socket down with it.
  defp matches?(nil, _payload), do: true

  defp matches?(match, payload) do
    match.(payload) not in [nil, false]
  rescue
    _error -> false
  end

  defp enqueue(%{keep: keep} = state, message) when keep != nil do
    if matches?(keep, message.payload), do: add_to_inbox(state, message), else: state
  end

  defp enqueue(state, message), do: add_to_inbox(state, message)

  defp add_to_inbox(%{inbox_size: @inbox_limit} = state, message) do
    Metrics.increment(state.metrics, "channel.messages.dropped")
    %{state | inbox: :queue.in(message, :queue.drop(state.inbox))}
  end

  defp add_to_inbox(state, message) do
    %{state | inbox: :queue.in(message, state.inbox), inbox_size: state.inbox_size + 1}
  end

  defp take_message(state, topic, event, match) do
    messages = :queue.to_list(state.inbox)
    waiter = {nil, topic, event, match, nil}

    case Enum.split_while(messages, &(not waiting_for?(waiter, &1))) do
      {before, [message | rest]} ->
        inbox = :queue.from_list(before ++ rest)
        {:ok, message, %{state | inbox: inbox, inbox_size: state.inbox_size - 1}}

      {_messages, []} ->
        :error
    end
  end

  defp disconnect(state, reason) do
    Metrics.increment(state.metrics, "ws.disconnects")
    # Before the replies below, so the VU's next socket finds it.
    hand_over(state)

    for {_ref, request} <- state.pending do
      count_error(state, request.metric)
      GenServer.reply(request.from, {:error, {:closed, reason}})
    end

    for {from, _topic, _event, _match, _timer} <- state.waiters do
      GenServer.reply(from, {:error, {:closed, reason}})
    end

    Mint.HTTP.close(state.conn)
    {:stop, :normal, %{state | pending: %{}, waiters: []}}
  end

  # A message that cannot be encoded fails the call that sent it, where the
  # exception is raised again, rather than the socket.
  defp send_message(state, message) do
    case encode(state, message) do
      {:ok, frame} -> send_frame(state, frame)
      {:raise, exception} -> {:raise, exception}
    end
  end

  defp encode(state, message) do
    {:ok, state.serializer.encode(message)}
  rescue
    exception -> {:raise, exception}
  end

  defp send_frame(state, frame) do
    case Connection.send_frame(state.conn, state.ref, state.websocket, frame) do
      {:ok, conn, websocket} ->
        {:ok, %{state | conn: conn, websocket: websocket}}

      {:error, conn, websocket, reason} ->
        {:error, %{state | conn: conn, websocket: websocket}, reason}
    end
  end

  defp next_ref(state) do
    ref = state.next_ref + 1
    {Integer.to_string(ref), %{state | next_ref: ref}}
  end

  defp schedule_heartbeat(%{heartbeat_interval: nil} = state), do: state

  defp schedule_heartbeat(state) do
    Process.send_after(self(), :heartbeat, state.heartbeat_interval)
    state
  end

  defp record_time(_state, nil, _started_at), do: :ok

  defp record_time(state, metric, started_at),
    do: Metrics.record_since(state.metrics, metric, started_at)

  defp count_error(_state, nil), do: :ok
  defp count_error(state, metric), do: Metrics.increment(state.metrics, metric <> ".errors")

  defp start_timer(_message, :infinity), do: nil
  defp start_timer(message, timeout), do: Process.send_after(self(), message, timeout)

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(timer), do: Process.cancel_timer(timer, async: true, info: false)
end
