defmodule Stampede.Baseline do
  @moduledoc false

  # Runs repeated to tell a change from noise, and checked against a
  # baseline run: thresholds relative to the baseline, such as p95: "+15%",
  # and a default rule for every timing both runs have. A timing only counts
  # as slower when every repeated run was over the limit, not just the
  # median, and as "maybe slower" when only some were.

  alias Stampede.Result

  @stats [:p50, :p90, :p95, :p99]
  @timing_stats [:min, :mean, :p50, :p90, :p95, :p99, :max]

  ## Repeated runs

  # One result from several runs of the same scenario: each number is the
  # median of the runs', and each timing's percentiles keep their range as
  # `:spread`, as {min, max}. The timeline, server and limit are the run
  # closest to the median's.
  def combine([result]), do: %{result | runs: 1}

  def combine([first | _] = results) do
    names =
      results
      |> Enum.map(&MapSet.new(Map.keys(&1.metrics)))
      |> Enum.reduce(&MapSet.intersection/2)

    metrics =
      Map.new(names, fn name ->
        summaries = Enum.map(results, & &1.metrics[name])
        {name, combine_metric(summaries)}
      end)

    spread =
      for name <- names, match?(%{type: :timing}, first.metrics[name]), into: %{} do
        {name,
         Map.new(@stats, fn stat ->
           values = Enum.map(results, &get_in(&1.metrics, [name, stat]))
           {stat, [Enum.min(values), Enum.max(values)]}
         end)}
      end

    middle = middle_run(results, metrics)

    errors =
      results
      |> Enum.flat_map(& &1.errors)
      |> Enum.group_by(& &1.message, & &1.count)
      |> Enum.map(fn {message, counts} -> %{message: message, count: Enum.sum(counts)} end)
      |> Enum.sort_by(&(-&1.count))

    %{middle | metrics: metrics, errors: errors, runs: length(results), spread: spread}
  end

  defp combine_metric([%{type: :timing} | _] = summaries) do
    base = hd(summaries)
    Map.merge(base, Map.new([:count, :rate | @timing_stats], &{&1, median(summaries, &1)}))
  end

  defp combine_metric([%{type: :check} | _] = summaries) do
    passed = median(summaries, :passed)
    failed = median(summaries, :failed)
    count = passed + failed

    %{
      type: :check,
      count: count,
      rate: median(summaries, :rate),
      passed: passed,
      failed: failed,
      failed_rate: if(count > 0, do: failed / count, else: 0.0)
    }
  end

  defp combine_metric([summary | _] = summaries) do
    %{summary | count: median(summaries, :count), rate: median(summaries, :rate)}
  end

  defp median(summaries, stat) do
    values = summaries |> Enum.map(&Map.fetch!(&1, stat)) |> Enum.sort()
    count = length(values)
    middle = div(count, 2)

    median =
      if rem(count, 2) == 1,
        do: Enum.at(values, middle),
        else: (Enum.at(values, middle - 1) + Enum.at(values, middle)) / 2

    if Enum.all?(values, &is_integer/1), do: round(median), else: median
  end

  # The run whose main timing's p95 is closest to the median's.
  defp middle_run(results, metrics) do
    name =
      Enum.find(~w(channel.join live.join http.request ws.connect iteration), fn name ->
        match?(%{type: :timing}, metrics[name])
      end)

    if name do
      target = metrics[name].p95
      Enum.min_by(results, &abs(&1.metrics[name].p95 - target))
    else
      hd(results)
    end
  end

  ## Against a baseline

  # The limits a run is checked by against `baseline`: those of `thresholds`
  # relative to it, and `default`, the share every timing's p95 may grow by,
  # unless a threshold says otherwise. `baseline` is a decoded result, as
  # `mix stampede.run --out` writes them.
  def check(%Result{} = result, baseline, relative, default) do
    judged = for {metric, stat, _change} <- relative, into: MapSet.new(), do: {metric, stat}

    defaults =
      if default do
        for {name, %{type: :timing}} <- result.metrics,
            not String.starts_with?(name, "server."),
            not MapSet.member?(judged, {name, :p95}),
            match?(%{"type" => "timing"}, baseline["metrics"][name]),
            do: {name, :p95, default}
      else
        []
      end

    for {metric, stat, change} <- Enum.sort(relative ++ defaults) do
      base = get_in(baseline, ["metrics", metric, Atom.to_string(stat)])
      value = get_in(result.metrics, [metric, stat])
      range = get_in(result.spread || %{}, [metric, stat])
      base_range = get_in(baseline, ["spread", metric, Atom.to_string(stat)])

      check(metric, stat, change, base, value, range, base_range)
    end
  end

  defp check(metric, stat, change, base, value, range, base_range) do
    limit = if is_number(base), do: base * (1 + change / 100)
    best = if range, do: Enum.min(range), else: value

    status =
      cond do
        limit == nil or value == nil -> :no_baseline
        best > limit -> :slower
        value > limit -> :maybe_slower
        true -> :pass
      end

    %{
      metric: metric,
      stat: stat,
      change: change,
      base: base,
      base_range: base_range,
      value: value,
      range: range,
      limit: limit,
      status: status
    }
  end

  # Thresholds relative to a baseline, such as {"channel.join", p95: "+15%"},
  # as {metric, stat, percent}, apart from the others.
  def split_thresholds(thresholds) do
    Enum.reduce(thresholds, {[], []}, fn
      {metric, limits}, {absolute, relative} when is_binary(metric) and is_list(limits) ->
        {rel, abs} = Enum.split_with(limits, fn {_stat, limit} -> is_binary(limit) end)

        relative =
          relative ++
            for {stat, limit} <- rel do
              if stat not in @timing_stats do
                raise ArgumentError,
                      "expected a threshold relative to the baseline to be on a timing, " <>
                        "such as p95, got: #{inspect(stat)}"
              end

              {metric, stat, percent!(limit)}
            end

        {if(abs == [], do: absolute, else: absolute ++ [{metric, abs}]), relative}

      other, {absolute, relative} ->
        {absolute ++ [other], relative}
    end)
  end

  @doc false
  def percent!(limit) when is_binary(limit) do
    case Regex.run(~r/^\+(\d+(?:\.\d+)?)%$/, String.trim(limit)) do
      [_, number] ->
        {value, ""} = Float.parse(number)
        value

      nil ->
        raise ArgumentError,
              "expected a limit relative to the baseline to be like \"+15%\", got: #{inspect(limit)}"
    end
  end

  def percent!(limit) when is_number(limit) and limit >= 0, do: limit / 1

  def percent!(limit) do
    raise ArgumentError, "expected a regression limit to be a percent, got: #{inspect(limit)}"
  end
end
