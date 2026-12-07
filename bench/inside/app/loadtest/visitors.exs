defmodule Postapp.Load.Visitors do
  use Stampede.Scenario

  # Visitors who read the feed, some of them the fixed one, and some who
  # chat for a bit, each with a token of their own, as an API client has.
  @impl true
  def run(vu) do
    token = [{"authorization", "Bearer visitor-#{vu.id}-#{vu.iteration}"}]
    {:ok, _} = Stampede.HTTP.get("http://127.0.0.1:4100/api/feed", headers: token)
    Process.sleep(Enum.random(200..600))

    if rem(vu.iteration, 3) == 0 do
      {:ok, _} = Stampede.HTTP.get("http://127.0.0.1:4100/api/feed_fixed", headers: token)
      Process.sleep(Enum.random(200..600))
    end

    if rem(vu.iteration, 2) == 0 do
      {:ok, socket} = Stampede.Channels.connect("ws://127.0.0.1:4100/socket/websocket")
      {:ok, _} = Stampede.Channels.join(socket, "room:#{rem(vu.id, 5)}")

      for _ <- 1..3 do
        Process.sleep(Enum.random(100..300))
        {:ok, _} = Stampede.Channels.push(socket, "room:#{rem(vu.id, 5)}", "shout", %{body: "hi #{vu.id}"})
      end
    end
  end
end
