defmodule Stampede.Channels.DeliveryTest do
  use ExUnit.Case, async: true

  # Killing a connection from the server logs its channel's exit.
  @moduletag :capture_log

  alias Stampede.{Channels, Metrics}

  setup do
    metrics = Metrics.new()
    Metrics.put_current(metrics)

    %{
      url: Stampede.TestEndpoint.socket_url(),
      metrics: metrics,
      topic: "room:#{System.unique_integer([:positive])}"
    }
  end

  defp count(metrics, name), do: Metrics.count(Metrics.rows(metrics), name)

  # Messages arrive on other processes, so the counts are read until they
  # reach what's expected, or the time is up.
  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("not reached, counters: #{inspect(counters())}")

      true ->
        Process.sleep(20)
        eventually(fun, tries - 1)
    end
  end

  defp counters do
    Enum.sort(for {{:counter, _}, _} = row <- Metrics.rows(Metrics.current()), do: row)
  end

  defp joined(url, topic, payload \\ %{}) do
    {:ok, socket} = Channels.connect(url)
    {:ok, _reply} = Channels.join(socket, topic, payload)
    socket
  end

  defp send_tracked(socket, topic, event, n) do
    for _ <- 1..n, do: :ok = Channels.cast(socket, topic, event, %{"body" => "hi"}, track: true)
  end

  test "every VU in a room hears every tracked message once", %{url: url, metrics: m, topic: t} do
    [sender | _] = sockets = for _ <- 1..3, do: joined(url, t)

    send_tracked(sender, t, "shout", 20)

    eventually(fn -> count(m, "delivery.received") == 60 end)
    assert count(m, "delivery.lost") == 0
    assert count(m, "delivery.duplicates") == 0
    assert count(m, "delivery.latency") == 60
    assert length(sockets) == 3
  end

  test "untracked messages aren't checked", %{url: url, metrics: m, topic: t} do
    socket = joined(url, t)
    :ok = Channels.cast(socket, t, "shout", %{"body" => "hi"})

    eventually(fn -> count(m, "channel.messages") == 1 end)
    assert count(m, "delivery.received") == 0
  end

  test "messages the server skips count as lost", %{url: url, metrics: m, topic: t} do
    sender = joined(url, t)
    _receiver = joined(url, t, %{"drop_every" => 3})

    send_tracked(sender, t, "lossy", 30)

    # The sender hears all 30, the receiver 20. Its last skipped message, 30,
    # is after the last one it heard, so only 3, 6, ..., 27 are seen missing.
    eventually(fn -> count(m, "delivery.received") == 50 end)
    assert count(m, "delivery.lost") == 9
    assert count(m, "delivery.missed") == 0
  end

  test "a message the server sends twice counts as a duplicate", %{url: url, metrics: m, topic: t} do
    socket = joined(url, t)
    send_tracked(socket, t, "twice", 5)

    eventually(fn -> count(m, "delivery.received") == 10 end)
    assert count(m, "delivery.duplicates") == 5
    assert count(m, "delivery.lost") == 0
  end

  test "messages sent while a VU's connection was down count as missed, and the rejoin is timed",
       %{url: url, metrics: m, topic: t} do
    sender = joined(url, t)
    receiver = joined(url, t)

    send_tracked(sender, t, "shout", 3)
    eventually(fn -> count(m, "delivery.received") == 6 end)

    ref = Process.monitor(receiver)
    :ok = Channels.cast(receiver, t, "drop_me")
    assert_receive {:DOWN, ^ref, :process, ^receiver, _reason}, 5_000

    send_tracked(sender, t, "shout", 3)
    eventually(fn -> count(m, "delivery.received") == 9 end)

    _receiver = joined(url, t)
    send_tracked(sender, t, "shout", 1)

    eventually(fn -> count(m, "delivery.received") == 11 end)
    assert count(m, "delivery.missed") == 3
    assert count(m, "delivery.lost") == 0
    assert count(m, "channel.rejoin") == 1
  end

  test "a VU that heard nothing before its connection dropped still has its rejoin timed",
       %{url: url, metrics: m, topic: t} do
    socket = joined(url, t)

    ref = Process.monitor(socket)
    :ok = Channels.cast(socket, t, "drop_me")
    assert_receive {:DOWN, ^ref, :process, ^socket, _reason}, 5_000

    _socket = joined(url, t)
    assert count(m, "channel.rejoin") == 1
  end

  test "a failed rejoin, then a closed socket, still leaves the rejoin owed",
       %{url: url, metrics: m, topic: t} do
    sender = joined(url, t)
    receiver = joined(url, t)
    send_tracked(sender, t, "shout", 1)
    eventually(fn -> count(m, "delivery.received") == 2 end)

    ref = Process.monitor(receiver)
    :ok = Channels.cast(receiver, t, "drop_me")
    assert_receive {:DOWN, ^ref, :process, ^receiver, _reason}, 5_000

    {:ok, retry} = Channels.connect(url)
    assert {:error, %{"reason" => "refused"}} = Channels.join(retry, t, %{"refuse" => true})
    :ok = Channels.close(retry)

    send_tracked(sender, t, "shout", 2)
    eventually(fn -> count(m, "delivery.received") == 4 end)

    _receiver = joined(url, t)
    send_tracked(sender, t, "shout", 1)

    eventually(fn -> count(m, "delivery.received") == 6 end)
    assert count(m, "channel.rejoin") == 1
    assert count(m, "delivery.missed") == 2
  end

  test "a rejoin that times out is still owed", %{url: url, metrics: m, topic: t} do
    socket = joined(url, t)
    ref = Process.monitor(socket)
    :ok = Channels.cast(socket, t, "drop_me")
    assert_receive {:DOWN, ^ref, :process, ^socket, _reason}, 5_000

    {:ok, retry} = Channels.connect(url)
    assert {:error, :timeout} = Channels.join(retry, t, %{"slow" => 300}, timeout: 50)
    :ok = Channels.close(retry)

    _socket = joined(url, t)
    assert count(m, "channel.rejoin") == 1
  end

  test "a VU that leaves on purpose isn't owed what was sent meanwhile",
       %{url: url, metrics: m, topic: t} do
    sender = joined(url, t)
    receiver = joined(url, t)

    send_tracked(sender, t, "shout", 3)
    eventually(fn -> count(m, "delivery.received") == 6 end)
    :ok = Channels.close(receiver)

    send_tracked(sender, t, "shout", 3)
    eventually(fn -> count(m, "delivery.received") == 9 end)
    _receiver = joined(url, t)
    send_tracked(sender, t, "shout", 1)

    eventually(fn -> count(m, "delivery.received") == 11 end)
    assert count(m, "delivery.missed") == 0
    assert count(m, "delivery.lost") == 0
    assert count(m, "channel.rejoin") == 0
    refute_received {Stampede.Delivery, :handover, _kind, _}
  end

  test "leaving a topic forgets it too", %{url: url, metrics: m, topic: t} do
    sender = joined(url, t)
    receiver = joined(url, t)

    send_tracked(sender, t, "shout", 2)
    eventually(fn -> count(m, "delivery.received") == 4 end)
    :ok = Channels.leave(receiver, t)

    send_tracked(sender, t, "shout", 2)
    # The sender hears them, so they've gone out before the receiver is back.
    eventually(fn -> count(m, "delivery.received") == 6 end)
    {:ok, _reply} = Channels.join(receiver, t)
    send_tracked(sender, t, "shout", 1)

    eventually(fn -> count(m, "delivery.received") == 8 end)
    assert count(m, "delivery.missed") + count(m, "delivery.lost") == 0
  end

  test "messages that still come on a topic left on purpose aren't counted",
       %{url: url, metrics: m, topic: t} do
    sender = joined(url, t)
    receiver = joined(url, t, %{"slow_leave" => 300})

    send_tracked(sender, t, "shout", 2)
    eventually(fn -> count(m, "delivery.received") == 4 end)
    :ok = Channels.leave(receiver, t)

    # The server replied to the leave, but its channel hears the topic until
    # it has stopped, so the receiver gets these too.
    send_tracked(sender, t, "shout", 2)
    eventually(fn -> count(m, "channel.messages") == 8 end)
    assert count(m, "delivery.received") == 6

    Process.sleep(300)
    {:ok, _reply} = Channels.join(receiver, t)
    send_tracked(sender, t, "shout", 1)

    eventually(fn -> count(m, "delivery.received") == 8 end)
    assert count(m, "delivery.missed") + count(m, "delivery.lost") == 0
  end

  test "a connection that fails gives the handover back for the next try", %{url: url, topic: t} do
    sender = joined(url, t)
    send_tracked(sender, t, "shout", 1)

    ref = Process.monitor(sender)
    :ok = Channels.cast(sender, t, "drop_me")
    assert_receive {:DOWN, ^ref, :process, ^sender, _reason}, 5_000

    assert {:error, _reason} = Channels.connect("ws://127.0.0.1:1/socket")
    assert_received {Stampede.Delivery, :handover, :channels, %{sender: %{seqs: %{^t => 1}}}}
  end

  test "a reconnected sender goes on counting where it was", %{url: url, topic: t} do
    test = self()

    # The receiver counts into a table of its own, as its connection stays
    # up. (The sender's own socket may rightly miss its echo of the last
    # message before its connection dropped.)
    received = Metrics.new()

    receiver =
      spawn_link(fn ->
        Metrics.put_current(received)
        _socket = joined(url, t)
        send(test, :joined)
        Process.sleep(:infinity)
      end)

    assert_receive :joined, 5_000
    sender = joined(url, t)
    send_tracked(sender, t, "shout", 2)

    ref = Process.monitor(sender)
    :ok = Channels.cast(sender, t, "drop_me")
    assert_receive {:DOWN, ^ref, :process, ^sender, _reason}, 5_000

    sender = joined(url, t)
    send_tracked(sender, t, "shout", 2)

    # Seqs 1 to 4 from one sender, with no gap.
    eventually(fn -> count(received, "delivery.received") == 4 end)
    assert count(received, "delivery.lost") + count(received, "delivery.missed") == 0
    assert Process.alive?(receiver)
  end

  # The test channel counts every tracked message it pushes to each
  # subscriber, with code that shares nothing with Stampede's, and the two
  # counts must agree exactly.
  test "agrees with what the server counted it pushed", %{metrics: m, url: url} do
    topics = for i <- 1..2, do: "room:server-count-#{i}-#{System.unique_integer([:positive])}"
    sockets = for topic <- topics, _ <- 1..50, do: {topic, joined(url, topic)}

    for {topic, socket} <- sockets, _ <- 1..10 do
      :ok = Channels.cast(socket, topic, "lossy", %{"body" => "hi"}, track: true)
    end

    # 2 rooms of 50 VUs, each sending 10: 50 * 10 * 50 per room.
    pushed = fn ->
      Enum.sum(for t <- topics, do: :ets.lookup_element(:stampede_test_pushes, t, 2, 0))
    end

    eventually(fn -> pushed.() == 50_000 end, 500)
    eventually(fn -> count(m, "delivery.received") == 50_000 end, 500)

    assert count(m, "delivery.lost") + count(m, "delivery.missed") == 0
    assert count(m, "delivery.duplicates") == 0
    assert count(m, "delivery.latency") == 50_000
  end

  test "track: true needs a map payload", %{url: url, topic: t} do
    socket = joined(url, t)

    assert_raise ArgumentError, ~r/needs a map payload/, fn ->
      Channels.cast(socket, t, "shout", {:binary, "x"}, track: true)
    end
  end

  test "in a run, with a threshold on lost messages" do
    result =
      Stampede.run(Stampede.Test.TrackedChat,
        graceful_stop: 10_000,
        thresholds: [{"delivery.lost", count: 0}, {"delivery.missed", count: 0}]
      )

    assert result.passed?
    assert result.metrics["delivery.received"].count > 0
    assert result.metrics["delivery.latency"].p95 < 1_000

    html = Stampede.Reporter.to_html(result)

    assert html =~
             ~r{<div class="tile good"><span>Lost</span><strong>0</strong><small>of [\d,]+ tracked messages</small>}

    assert html =~ "<span>Missed while away</span><strong>0</strong>"
    assert html =~ "<span>Delivery p95</span>"
    refute html =~ "Rejoin p95"
  end
end
