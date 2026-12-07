defmodule Roomapp.Load.Work do
  use Stampede.Scenario

  # 50 requests a second, far below what the app can take, so the time of
  # each request is the handler's own plus the trip, not queueing.
  @impl true
  def options, do: [rate: 50, duration: [second: 30], max_vus: 100]

  @impl true
  def run(_vu) do
    {:ok, %{status: 200}} = Stampede.HTTP.get("http://localhost:4000/api/work")
  end
end
