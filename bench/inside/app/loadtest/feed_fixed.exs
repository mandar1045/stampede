defmodule Postapp.Load.FeedFixed do
  use Stampede.Scenario

  @impl true
  def options do
    [
      thresholds: [{"http.request", p95: 100}],
      find_limit: [step: 20, up_to: 1_000, hold: [second: 15]]
    ]
  end

  @impl true
  def run(_vu) do
    {:ok, response} = Stampede.HTTP.get("http://127.0.0.1:4100/api/feed_fixed")
    Stampede.check("status 200", response.status == 200)
  end
end
