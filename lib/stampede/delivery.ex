defmodule Stampede.Delivery do
  @moduledoc false

  # Checks that tracked messages reach every VU, once and in order.
  #
  # A tracked message carries a marker, `[sender, seq, sent_at]`, under the
  # "_stampede" key of its payload. `sender` is a random integer per sending
  # socket, `seq` counts that sender's tracked messages on one topic from 1,
  # and `sent_at` is the sender's OS time in microseconds.
  #
  # Raw WebSockets and LiveViews have no topic a receiver can see, so their
  # messages are sent on named streams instead, each with an id of its own,
  # and receivers tell them apart by id alone.
  #
  # A receiver keeps, for each topic and sender, the highest seq it has seen
  # and the gaps below it, so it can tell lost, late and repeated messages
  # apart:
  #
  #   * a jump past the next seq is a gap: its messages count as lost, or as
  #     missed when the gap spans a connection that dropped
  #   * a message from a gap is late: it counts as reordered, and is taken
  #     back off lost or missed
  #   * a seq below the lowest heard is late too, but takes nothing back, as
  #     nothing was counted before the first message heard. The seqs between
  #     it and the lowest are kept as an :early gap, which counts nothing
  #   * any other seq at or below the highest is a duplicate
  #
  # Gaps are kept as ranges, the newest first, and at most @max_gaps of them
  # per sender. A message from a gap that was let go counts as a duplicate.

  @key "_stampede"
  @max_gaps 32
  @max_id 9_007_199_254_740_991

  # What a sending socket knows: its id and the last seq sent on each topic,
  # and the id and last seq of each stream.
  defmodule Sender do
    @moduledoc false
    defstruct [:id, seqs: %{}, streams: %{}]
  end

  # One sender as heard on one topic is a tuple, `{min, max, gaps,
  # resumed?}`: the lowest and highest seqs heard, the gaps, and whether the
  # next gap spans a drop. A VU can hear hundreds of senders, so it's kept
  # as small as it can be.

  def key, do: @key

  def new_sender, do: %Sender{id: :rand.uniform(@max_id)}

  # The payload with its marker, and the sender as it is once the message is
  # out. The caller keeps the new sender only when the frame was written.
  def stamp(%Sender{} = sender, topic, payload) when is_map(payload) do
    seq = Map.get(sender.seqs, topic, 0) + 1
    marker = [sender.id, seq, System.os_time(:microsecond)]
    {Map.put(payload, @key, marker), %{sender | seqs: Map.put(sender.seqs, topic, seq)}}
  end

  def stamp(_sender, _topic, payload) do
    raise ArgumentError,
          "track: true needs a map payload, to carry the #{inspect(@key)} marker, " <>
            "got: #{inspect(payload)}"
  end

  # Stamps a message of a named stream. `value` is a map, or a form's fields
  # already encoded, as LiveView sends them, which get the marker as
  # `_stampede[]` fields.
  def stamp_stream(%Sender{} = sender, stream, value) do
    {id, seq} =
      case sender.streams do
        %{^stream => {id, seq}} -> {id, seq + 1}
        _streams -> {:rand.uniform(@max_id), 1}
      end

    marker = [id, seq, System.os_time(:microsecond)]
    {put_marker(value, marker), %{sender | streams: Map.put(sender.streams, stream, {id, seq})}}
  end

  defp put_marker(value, marker) when is_map(value), do: Map.put(value, @key, marker)

  defp put_marker(value, marker) when is_binary(value) do
    fields = URI.encode_query(for part <- marker, do: {@key <> "[]", part})
    if value == "", do: fields, else: value <> "&" <> fields
  end

  defp put_marker(value, _marker) do
    raise ArgumentError,
          "track needs a map payload, to carry the #{inspect(@key)} marker, " <>
            "got: #{inspect(value)}"
  end

  # `{:ok, sender, seq, sent_at}` for a payload with a valid marker. A marker
  # that went through a form comes back as strings.
  def marker(%{@key => [sender, seq, sent_at]})
      when is_integer(sender) and is_integer(seq) and seq > 0 and is_integer(sent_at),
      do: {:ok, sender, seq, sent_at}

  def marker(%{@key => [sender, seq, sent_at]})
      when is_binary(sender) and is_binary(seq) and is_binary(sent_at) do
    with {sender, ""} <- Integer.parse(sender),
         {seq, ""} when seq > 0 <- Integer.parse(seq),
         {sent_at, ""} <- Integer.parse(sent_at) do
      {:ok, sender, seq, sent_at}
    else
      _other -> :error
    end
  end

  def marker(_payload), do: :error

  # The markers in a raw text frame, wherever the server put them, as
  # `{sender, seq, sent_at}`. Frames without one cost a byte search.
  def scan(text) when is_binary(text) do
    quoted = ~s("#{@key}")

    for {at, length} <- :binary.matches(text, quoted),
        rest = binary_part(text, at + length, byte_size(text) - at - length),
        {:ok, sender, seq, sent_at} <- [parse_marker(rest)],
        do: {sender, seq, sent_at}
  end

  # Reads `: [sender, seq, sent_at]`, with any spaces, and numbers that may
  # be quoted.
  defp parse_marker(rest) do
    with ":" <> rest <- skip_spaces(rest),
         "[" <> rest <- skip_spaces(rest),
         {sender, "," <> rest} <- parse_number(rest),
         {seq, "," <> rest} when seq > 0 <- parse_number(rest),
         {sent_at, "]" <> _rest} <- parse_number(rest) do
      {:ok, sender, seq, sent_at}
    else
      _other -> :error
    end
  end

  defp parse_number(text) do
    {quote?, text} =
      case skip_spaces(text) do
        "\"" <> text -> {true, text}
        text -> {false, text}
      end

    with {number, rest} <- Integer.parse(text),
         true <- number >= 0,
         {:ok, rest} <- close_quote(rest, quote?) do
      {number, skip_spaces(rest)}
    else
      _other -> :error
    end
  end

  defp close_quote("\"" <> rest, true), do: {:ok, rest}
  defp close_quote(_rest, true), do: :error
  defp close_quote(rest, false), do: {:ok, rest}

  defp skip_spaces(<<c, rest::binary>>) when c in [?\s, ?\t, ?\n, ?\r], do: skip_spaces(rest)
  defp skip_spaces(text), do: text

  # Takes in one tracked message from `sender` with `seq`. Returns the new
  # state of that sender on the topic, or `nil` if it was never heard, and
  # the counters to add, as `{name, amount}`.
  def observe(nil, seq) do
    {{seq, seq, [], false}, [{"delivery.received", 1}]}
  end

  def observe({min, max, gaps, _resumed?}, seq) when seq == max + 1 do
    {{min, seq, gaps, false}, [{"delivery.received", 1}]}
  end

  def observe({min, max, gaps, resumed?}, seq) when seq > max + 1 do
    kind = if resumed?, do: :missed, else: :lost
    gaps = add_gap(gaps, {max + 1, seq - 1, kind})
    {{min, seq, gaps, false}, [{"delivery.received", 1}, {counter(kind), seq - max - 1}]}
  end

  # Older than anything heard from the sender: late, but from before the
  # first message heard, where nothing was counted as lost.
  def observe({min, max, gaps, resumed?}, seq) when seq < min do
    gaps = if seq < min - 1, do: add_gap(gaps, {seq + 1, min - 1, :early}), else: gaps
    {{seq, max, gaps, resumed?}, [{"delivery.received", 1}, {"delivery.reordered", 1}]}
  end

  def observe({min, max, gaps, resumed?} = heard, seq) do
    case take_from_gaps(gaps, seq, []) do
      {:ok, :early, gaps} ->
        {{min, max, gaps, resumed?}, [{"delivery.received", 1}, {"delivery.reordered", 1}]}

      {:ok, kind, gaps} ->
        {{min, max, gaps, resumed?},
         [{"delivery.received", 1}, {"delivery.reordered", 1}, {counter(kind), -1}]}

      :error ->
        {heard, [{"delivery.received", 1}, {"delivery.duplicates", 1}]}
    end
  end

  def gaps({_min, _max, gaps, _resumed?}), do: gaps

  # Marks everything heard as resumed, for a VU whose connection or channel
  # was lost: the next gap from each sender spans the drop.
  def resume(heard_by_sender) do
    Map.new(heard_by_sender, fn {sender, heard} -> {sender, put_elem(heard, 3, true)} end)
  end

  defp add_gap(gaps, gap), do: Enum.take([gap | gaps], @max_gaps)

  defp take_from_gaps([], _seq, _seen), do: :error

  defp take_from_gaps([{from, to, kind} | rest], seq, seen) when seq >= from and seq <= to do
    split =
      cond do
        from == to -> []
        seq == from -> [{from + 1, to, kind}]
        seq == to -> [{from, to - 1, kind}]
        true -> [{seq + 1, to, kind}, {from, seq - 1, kind}]
      end

    {:ok, kind, Enum.reverse(seen, split ++ rest)}
  end

  defp take_from_gaps([gap | rest], seq, seen), do: take_from_gaps(rest, seq, [gap | seen])

  defp counter(:lost), do: "delivery.lost"
  defp counter(:missed), do: "delivery.missed"

  # Delivery latency from the marker's send time, never below zero, since the
  # sender's clock may be on another machine.
  def latency(sent_at) do
    microseconds = max(System.os_time(:microsecond) - sent_at, 0)
    System.convert_time_unit(microseconds, :microsecond, :native)
  end

  # A socket that tracks messages makes a new copy of what it heard with
  # each one, and with OTP's defaults the old copies pile up in its old heap
  # until it fills: about 79 KB a socket hearing 100 senders, against 29 KB
  # when every collection is a full one. With 2,000 VUs hearing 35,000
  # messages a second, that was 155 MB less for the load test, for 0.1
  # points more of its busy time. So a process switches to full collections
  # the first time it tracks a message. Sockets that track nothing keep the
  # defaults.
  def sweep_fully do
    if Process.get(__MODULE__) == nil do
      Process.put(__MODULE__, :swept)

      try do
        :erlang.process_flag(:fullsweep_after, 0)
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  ## Handing over to the VU's next socket

  # A socket whose connection dropped sends what it knew to the VU that owns
  # it, inside a run. The VU's next socket of the same kind (`:channels` or
  # `:ws`) picks it up when it connects.
  def hand_over(owner, kind, handover) do
    send(owner, {__MODULE__, :handover, kind, handover})
    :ok
  end

  def take_handover(kind) do
    receive do
      {__MODULE__, :handover, ^kind, handover} -> handover
    after
      0 -> nil
    end
  end
end
