defmodule Stampede.Compare do
  @moduledoc false

  # Two runs side by side, as JSON decoded from `mix stampede.run --out`, so
  # a run can be compared with one saved earlier on another machine: their
  # timings, where the app spent its time, and its queries.

  @stats ["p50", "p95", "p99"]

  # Every timing both runs have, with each percentile's change in percent,
  # and the most it may change from `limit_for.(metric, stat)`, or nil. When
  # the head was repeated, it only regressed if every run did, and `maybe?`
  # says when only some did.
  def timings(base, head, limit_for \\ fn _metric, _stat -> nil end) do
    for {name, %{"type" => "timing"} = new} <- Enum.sort(head["metrics"] || %{}),
        %{"type" => "timing"} = old <- [(base["metrics"] || %{})[name]],
        stat <- @stats do
      change = change(old[stat], new[stat])
      limit = limit_for.(name, stat)

      best =
        case get_in(head, ["spread", name, stat]) do
          [low, _high] -> change(old[stat], low)
          _single_run -> change
        end

      %{
        metric: name,
        stat: stat,
        base: old[stat],
        head: new[stat],
        change: change,
        limit: limit,
        regressed?: limit != nil and best > limit,
        maybe?: limit != nil and change > limit and best <= limit
      }
    end
  end

  # How the share of the busiest processes' work in each function changed, in
  # points, for the functions that had at least 1% in either run, the biggest
  # changes first.
  @shown 10

  def functions(base, head) do
    old = shares(base)
    new = shares(head)

    if old == %{} or new == %{} do
      []
    else
      (Map.keys(old) ++ Map.keys(new))
      |> Enum.uniq()
      |> Enum.map(fn function ->
        a = Map.get(old, function, 0.0)
        b = Map.get(new, function, 0.0)
        %{function: function, base: a, head: b, change: (b - a) * 100}
      end)
      |> Enum.filter(&(max(&1.base, &1.head) >= 0.01 and abs(&1.change) >= 1))
      |> Enum.sort_by(&{-abs(&1.change), &1.function})
      |> Enum.take(@shown)
    end
  end

  defp shares(run) do
    case get_in(run, ["server", "profile", "functions"]) do
      [_ | _] = functions -> Map.new(functions, &{&1["function"], &1["self"]})
      _none -> %{}
    end
  end

  # How each query both runs timed changed at p95, and how often it ran, the
  # biggest changes first.
  def queries(base, head) do
    old = Map.new(get_in(base, ["server", "queries"]) || [], &{&1["query"], &1})

    for new <- get_in(head, ["server", "queries"]) || [],
        %{} = before <- [old[new["query"]]] do
      %{
        query: new["query"],
        base: before["p95"],
        head: new["p95"],
        change: change(before["p95"], new["p95"]),
        base_count: before["count"],
        head_count: new["count"]
      }
    end
    |> Enum.sort_by(&{-abs(&1.change), &1.query})
    |> Enum.take(@shown)
  end

  defp change(old, _new) when old == 0, do: 0.0
  defp change(old, new), do: (new - old) / old * 100
end
