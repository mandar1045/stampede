defmodule Stampede.DeliveryStreamsTest do
  # The delivery check over raw WebSockets and LiveView's push_event/3,
  # against the test app's chat rooms.
  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias Stampede.{LiveView, Metrics, TestEndpoint, WebSocket}

  setup do
    metrics = Metrics.new()
    Metrics.put_current(metrics)
    %{metrics: metrics, room: "r#{System.unique_integer([:positive])}"}
  end

  defp count(metrics, name), do: Metrics.count(Metrics.rows(metrics), name)

  defp eventually(fun, tries \\ 150) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        counters =
          for {{:counter, _}, _} = row <- Metrics.rows(Metrics.current()), do: row

        flunk("not reached, counters: #{inspect(Enum.sort(counters))}")

      true ->
        Process.sleep(20)
        eventually(fun, tries - 1)
    end
  end

  defp server_pushes(key) do
    case :ets.lookup(:stampede_test_pushes, key) do
      [{_key, count}] -> count
      [] -> 0
    end
  end

  # Each VU in a test is a process of its own, as in a run, so a dropped
  # connection's handover goes to the right mailbox.
  defp vu(fun) do
    metrics = Metrics.current()
    test = self()

    pid =
      spawn_link(fn ->
        Metrics.put_current(metrics)
        vu_loop(fun.(), test)
      end)

    pid
  end

  defp vu_loop(state, test) do
    receive do
      {:do, fun, ref} ->
        {reply, state} = fun.(state)
        send(test, {ref, reply})
        vu_loop(state, test)
    end
  end

  defp on(vu, fun) do
    ref = make_ref()
    send(vu, {:do, fun, ref})

    receive do
      {^ref, reply} -> reply
    after
      5_000 -> flunk("VU didn't answer")
    end
  end

  defp ws!(room, query \\ []) do
    {:ok, ws} = WebSocket.connect(TestEndpoint.room_url(room, query))
    ws
  end

  defp say(ws, n, opts \\ [track: true]) do
    for i <- 1..n, do: :ok = WebSocket.send(ws, %{"body" => "hi #{i}"}, opts)
  end

  describe "raw WebSockets" do
    test "every VU in a room hears every tracked message once", %{metrics: m, room: room} do
      [sender | _] = for _ <- 1..3, do: ws!(room)
      Process.sleep(50)

      say(sender, 20)

      eventually(fn -> count(m, "delivery.received") == 60 end)
      assert count(m, "delivery.lost") == 0
      assert count(m, "delivery.duplicates") == 0
      assert count(m, "delivery.latency") == 60
      assert count(m, "ws.messages.sent") == 20
      # Checked against what the server sent.
      assert server_pushes("ws_room:" <> room) == 60
    end

    test "untracked messages and binary frames aren't checked", %{metrics: m, room: room} do
      ws = ws!(room)
      Process.sleep(50)
      :ok = WebSocket.send(ws, %{"body" => "hi"})
      :ok = WebSocket.send(ws, {:binary, ~s({"_stampede":[1,1,1]})})

      eventually(fn -> count(m, "ws.messages") == 1 end)
      assert {:ok, {:text, text}} = WebSocket.await(ws)
      assert JSON.decode!(text) == %{"type" => "msg", "data" => %{"body" => "hi"}}
      assert count(m, "delivery.received") == 0
    end

    test "messages the server skips count as lost", %{metrics: m, room: room} do
      sender = ws!(room)
      _receiver = ws!(room, drop_every: 3)
      Process.sleep(50)

      say(sender, 30)

      # As with Channels, 30 itself comes after the receiver's last message.
      eventually(fn -> count(m, "delivery.received") == 50 end)
      assert count(m, "delivery.lost") == 9
      assert server_pushes("ws_room:" <> room) == 50
    end

    test "a message sent twice counts as a duplicate", %{metrics: m, room: room} do
      ws = ws!(room)
      Process.sleep(50)

      :ok = WebSocket.send(ws, %{"twice" => true}, track: true)

      eventually(fn -> count(m, "delivery.duplicates") == 1 end)
      assert count(m, "delivery.received") == 2
      assert count(m, "delivery.latency") == 1
    end

    test "named streams count apart", %{metrics: m, room: room} do
      ws = ws!(room)
      Process.sleep(50)

      for i <- 1..10 do
        stream = if rem(i, 2) == 0, do: "a", else: "b"
        :ok = WebSocket.send(ws, %{}, track: stream)
      end

      eventually(fn -> count(m, "delivery.received") == 10 end)
      assert count(m, "delivery.lost") == 0
    end

    test "messages sent while a VU was away count as missed, and its reconnect is timed",
         %{metrics: m, room: room} do
      sender = ws!(room)
      receiver = vu(fn -> ws!(room) end)
      Process.sleep(50)

      say(sender, 5)
      eventually(fn -> count(m, "delivery.received") == 10 end)

      # The server ends the receiver's connection.
      on(receiver, fn ws ->
        :ok = WebSocket.send(ws, "drop_me")
        {WebSocket.await(ws, match: fn _frame -> false end, timeout: 2_000), ws}
      end)

      eventually(fn -> count(m, "ws.disconnects") == 1 end)
      say(sender, 5)
      eventually(fn -> count(m, "delivery.received") == 15 end)

      on(receiver, fn _ws -> {:ok, ws!(room)} end)
      Process.sleep(50)
      say(sender, 1)

      eventually(fn -> count(m, "delivery.received") == 17 end)
      assert count(m, "delivery.missed") == 5
      assert count(m, "delivery.lost") == 0
      assert count(m, "ws.reconnect") == 1
    end

    test "a connection closed on purpose starts afresh", %{metrics: m, room: room} do
      sender = ws!(room)
      receiver = vu(fn -> ws!(room) end)
      Process.sleep(50)

      say(sender, 3)
      eventually(fn -> count(m, "delivery.received") == 6 end)
      on(receiver, fn ws -> {WebSocket.close(ws), nil} end)

      say(sender, 3)
      eventually(fn -> count(m, "delivery.received") == 9 end)
      on(receiver, fn nil -> {:ok, ws!(room)} end)
      Process.sleep(50)
      say(sender, 1)

      eventually(fn -> count(m, "delivery.received") == 11 end)
      assert count(m, "delivery.missed") == 0
      assert count(m, "delivery.lost") == 0
      assert count(m, "ws.reconnect") == 0
    end

    test "keep: only keeps matching frames for await, and counts the rest",
         %{metrics: m, room: room} do
      {:ok, ws} =
        WebSocket.connect(TestEndpoint.room_url(room),
          keep: &String.contains?(elem(&1, 1), "keep")
        )

      Process.sleep(50)
      for body <- ["skip", "keep", "skip"], do: :ok = WebSocket.send(ws, %{"body" => body})

      eventually(fn -> count(m, "ws.messages") == 3 end)
      assert {:ok, {:text, text}} = WebSocket.await(ws, 100)
      assert text =~ "keep"
      assert {:error, :timeout} = WebSocket.await(ws, 50)
    end

    test "track needs a map and a boolean or stream name", %{room: room} do
      ws = ws!(room)

      assert_raise ArgumentError, ~r/needs a map payload/, fn ->
        WebSocket.send(ws, "hi", track: true)
      end

      assert_raise ArgumentError, ~r/boolean or a string/, fn ->
        WebSocket.send(ws, %{}, track: :yes)
      end

      assert_raise ArgumentError, ~r/expected \{:text/, fn -> WebSocket.send(ws, 42) end
    end
  end

  describe "LiveView push_event/3" do
    defp chat!(room, query \\ "") do
      {:ok, view} = LiveView.connect(TestEndpoint.page_url("/chat/#{room}#{query}"))
      view
    end

    test "every VU in a room hears every tracked event once", %{metrics: m, room: room} do
      [sender | _] = for _ <- 1..3, do: chat!(room)

      for i <- 1..10 do
        {:ok, nil} = LiveView.click(sender, "say", %{"body" => "hi #{i}"}, track: true)
      end

      eventually(fn -> count(m, "delivery.received") == 30 end)
      assert count(m, "delivery.lost") == 0
      assert count(m, "delivery.duplicates") == 0
      assert count(m, "delivery.latency") == 30
      assert server_pushes("lv_room:" <> room) == 30
    end

    test "a form's tracked submit counts too", %{metrics: m, room: room} do
      sender = chat!(room)
      _receiver = chat!(room)

      for _ <- 1..5 do
        {:ok, nil} = LiveView.submit(sender, "say", %{"body" => "hi"}, track: "room")
      end

      eventually(fn -> count(m, "delivery.received") == 10 end)
      assert count(m, "delivery.lost") == 0
    end

    test "events the LiveView skips count as lost", %{metrics: m, room: room} do
      sender = chat!(room)
      _receiver = chat!(room, "?drop_every=4")

      for _ <- 1..20, do: {:ok, nil} = LiveView.click(sender, "say", %{}, track: true)

      # The receiver misses 4, 8, 12, 16 and 20; 20 comes after its last.
      eventually(fn -> count(m, "delivery.received") == 35 end)
      assert count(m, "delivery.lost") == 4
    end

    test "keep: only keeps matching diffs for await", %{metrics: m, room: room} do
      {:ok, view} =
        LiveView.connect(TestEndpoint.page_url("/chat/#{room}"), keep: fn _diff -> false end)

      for _ <- 1..3, do: {:ok, nil} = LiveView.click(view, "say", %{}, track: true)

      eventually(fn -> count(m, "delivery.received") == 3 end)
      assert {:error, :timeout} = LiveView.await(view, 50)
    end

    test "push_event/3 in an event's reply counts", %{metrics: m, room: room} do
      view = chat!(room)

      for _ <- 1..3, do: {:ok, nil} = LiveView.click(view, "echo", %{}, track: true)

      eventually(fn -> count(m, "delivery.received") == 3 end)
      assert count(m, "delivery.lost") == 0
    end

    test "untracked events aren't checked, and bad :track values raise",
         %{metrics: m, room: room} do
      view = chat!(room)
      {:ok, nil} = LiveView.click(view, "say", %{"body" => "hi"})
      Process.sleep(100)
      assert count(m, "delivery.received") == 0

      assert_raise ArgumentError, ~r/boolean or a string/, fn ->
        LiveView.click(view, "say", %{}, track: 1)
      end
    end
  end
end
