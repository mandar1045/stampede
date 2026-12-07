defmodule Stampede.DeliveryStreamsTest do
  # The delivery check over LiveView's push_event/3, against the test
  # app's chat room.
  use ExUnit.Case, async: true

  @moduletag :capture_log

  alias Stampede.{LiveView, Metrics, TestEndpoint}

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
