defmodule Stampede.Profile do
  @moduledoc false

  # What the probes saw inside the app, added up on the load test's side:
  # which kinds of process did the work, what the schedulers spent their
  # time on, where the busiest processes were when sampled, and how long each
  # query took. Kept in results as plain maps and lists, so they go through
  # JSON and back.

  alias Stampede.{Metrics, Plan}

  @window 5_000
  @functions 20
  @stacks 500
  @kinds 8
  @queries 20

  # Function names that only say a process was between two messages.
  @loops ~w(:gen_server. :gen_statem. :gen. :proc_lib.)

  ## Options

  # When to profile: at the end of each step of a --find-limit run, at the
  # given times of another run, or never. Only with a probe.
  def options!(_profile, false = _probe?, _limit?, _plan), do: nil
  def options!(false, _probe?, _limit?, _plan), do: nil
  def options!(nil, true, true, _plan), do: %{at: :steps, for: @window}
  def options!(nil, true, false, _plan), do: nil
  def options!(true, true, true, _plan), do: %{at: :steps, for: @window}
  def options!(true, true, false, plan), do: %{at: [div(Plan.duration(plan), 2)], for: @window}

  def options!(opts, true, limit?, plan) when is_list(opts) do
    opts = Keyword.validate!(opts, at: nil, for: @window)
    duration = Plan.milliseconds!(opts[:for])

    if duration < 1_000 do
      raise ArgumentError, "expected the profile's :for to be at least a second"
    end

    at =
      case opts[:at] do
        nil when limit? ->
          :steps

        nil ->
          [div(Plan.duration(plan), 2)]

        times when is_list(times) ->
          times |> Enum.map(&Plan.milliseconds!/1) |> Enum.sort()

        other ->
          raise ArgumentError,
                "expected the profile's :at to be a list of times, got: #{inspect(other)}"
      end

    %{at: at, for: duration}
  end

  def options!(other, _probe?, _limit?, _plan) do
    raise ArgumentError,
          "expected :profile to be true, false or a keyword list, got: #{inspect(other)}"
  end

  ## Profiles

  # Profiles from several nodes or windows, as one, or nil if there's none.
  def merge(raws) do
    case Enum.reject(raws, &is_nil/1) do
      [] ->
        nil

      raws ->
        Enum.reduce(
          raws,
          %{
            milliseconds: 0,
            processes: 0,
            running: 0,
            idle: 0,
            work: 0,
            dropped: 0,
            stacks: %{},
            lines: %{},
            windows: 0,
            platform: MapSet.new(),
            own: MapSet.new()
          },
          fn raw, acc ->
            %{
              milliseconds: max(acc.milliseconds, raw.milliseconds),
              processes: max(acc.processes, raw.processes),
              running: acc.running + raw.running,
              idle: acc.idle + raw.idle,
              work: acc.work + raw.work,
              dropped: acc.dropped + raw.dropped,
              windows: acc.windows + Map.get(raw, :windows, 1),
              platform: MapSet.union(acc.platform, MapSet.new(Map.get(raw, :platform, []))),
              own: MapSet.union(acc.own, MapSet.new(Map.get(raw, :own, []))),
              stacks:
                Enum.reduce(raw.stacks, acc.stacks, fn {frames, count}, stacks ->
                  Map.update(stacks, frames, count, &(&1 + count))
                end),
              lines:
                Enum.reduce(raw.lines, acc.lines, fn {frame, lines}, acc_lines ->
                  Enum.reduce(lines, acc_lines, fn {line, count}, acc_lines ->
                    Map.update(
                      acc_lines,
                      frame,
                      %{line => count},
                      &Map.update(&1, line, count, fn c -> c + count end)
                    )
                  end)
                end)
            }
          end
        )
    end
  end

  # A profile as results keep it: the functions the busy processes were in
  # most, the kinds of process those samples came from, and the stacks, for a
  # flame graph. Each stack's count is the work, in reductions, that its
  # samples stand for, and shares are of all of it.
  def summary(nil), do: nil
  def summary(%{work: 0} = profile), do: base(profile)

  def summary(profile) do
    stacks = Enum.sort_by(profile.stacks, fn {_frames, count} -> -count end)
    work = profile.work

    self =
      Enum.reduce(stacks, %{}, fn {frames, count}, acc ->
        Map.update(acc, List.last(frames), count, &(&1 + count))
      end)

    # A function counts once per sample, however deep it recursed.
    total =
      Enum.reduce(stacks, %{}, fn {[_kind | frames], count}, acc ->
        frames
        |> Enum.uniq()
        |> Enum.reduce(acc, &Map.update(&2, &1, count, fn c -> c + count end))
      end)

    # For a function that isn't the app's own, the nearest function of the
    # app's own that called it. When it couldn't tell which are the app's,
    # the nearest that isn't Erlang's or Elixir's.
    own? =
      if MapSet.size(profile.own) > 0,
        do: &MapSet.member?(profile.own, &1),
        else: &(not MapSet.member?(profile.platform, &1))

    callers =
      Enum.reduce(stacks, %{}, fn {[_kind | frames], count}, acc ->
        leaf = List.last(frames)

        case Enum.find(Enum.reverse(frames), own?) do
          nil ->
            acc

          ^leaf ->
            acc

          caller ->
            Map.update(
              acc,
              leaf,
              %{caller => count},
              &Map.update(&1, caller, count, fn c -> c + count end)
            )
        end
      end)

    functions =
      total
      |> Enum.map(fn {function, samples} ->
        own = Map.get(self, function, 0)

        caller =
          case callers[function] do
            nil -> nil
            map -> map |> Enum.max_by(&elem(&1, 1)) |> elem(0)
          end

        %{
          function: function,
          self: own / work,
          total: samples / work,
          line: line(profile.lines[function] || %{}),
          caller: caller,
          caller_line: caller && line(profile.lines[caller] || %{})
        }
      end)
      |> Enum.sort_by(&{-&1.self, -&1.total, &1.function})
      |> Enum.take(@functions)

    kinds =
      stacks
      |> Enum.reduce(%{}, fn {[kind | _frames], count}, acc ->
        Map.update(acc, kind, count, &(&1 + count))
      end)
      |> Enum.map(fn {kind, count} -> %{kind: kind, share: count / work} end)
      |> Enum.sort_by(&(-&1.share))
      |> Enum.take(@kinds)

    kept = Enum.take(stacks, @stacks)

    %{
      base(profile)
      | functions: functions,
        kinds: kinds,
        stacks: Enum.map(kept, fn {frames, count} -> %{frames: frames, count: count} end),
        platform: frames_in(kept, profile.platform),
        own: frames_in(kept, profile.own)
    }
  end

  defp frames_in(stacks, set) do
    for(
      {[_kind | frames], _count} <- stacks,
      frame <- frames,
      MapSet.member?(set, frame),
      uniq: true,
      do: frame
    )
    |> Enum.sort()
  end

  defp base(profile) do
    %{
      windows: Map.get(profile, :windows, 1),
      milliseconds: profile.milliseconds,
      processes: profile.processes,
      samples: profile.running,
      idle: profile.idle,
      functions: [],
      kinds: [],
      stacks: [],
      platform: [],
      own: []
    }
  end

  defp line(lines) when map_size(lines) == 0, do: nil
  defp line(lines), do: lines |> Enum.max_by(&elem(&1, 1)) |> elem(0)

  # The function the app spent the most time in, past the generic loops of
  # OTP's behaviours, with its share, if it was a real part of the time.
  @hot 0.2

  def hot_function(%{functions: functions} = profile) do
    if enough_samples?(profile),
      do:
        Enum.find(functions, &(&1.self >= @hot and not String.starts_with?(&1.function, @loops)))
  end

  def hot_function(_none), do: nil

  # Processes that are each busy for a moment at a time, such as one per
  # connection, are rarely caught running, and from a handful of samples the
  # shares say nothing.
  @few_samples 20

  def enough_samples?(profile), do: Map.get(profile, :samples, @few_samples) >= @few_samples

  ## Work by kind of process

  # What several looks at the processes found, as one: each kind's share of
  # the reductions, and the most processes of that kind seen at once.
  def work([]), do: nil

  def work(works) do
    reductions = works |> Enum.map(& &1.reductions) |> Enum.sum()

    by_kind =
      Enum.reduce(works, %{}, fn work, acc ->
        Enum.reduce(work.kinds, acc, fn %{kind: kind, reductions: r, processes: p}, acc ->
          Map.update(acc, kind, {r, p}, fn {r0, p0} -> {r0 + r, max(p0, p)} end)
        end)
      end)

    kinds =
      by_kind
      |> Enum.map(fn {kind, {r, p}} ->
        %{kind: kind, share: if(reductions > 0, do: r / reductions, else: 0.0), processes: p}
      end)
      |> Enum.sort_by(&(-&1.share))
      |> Enum.take(@kinds)

    shown = kinds |> Enum.map(& &1.share) |> Enum.sum()
    unseen = works |> Enum.map(& &1.unseen) |> Enum.sum()

    %{
      reductions: reductions,
      kinds: kinds,
      unseen: if(reductions > 0, do: unseen / reductions, else: 0.0),
      rest: max(1 - shown - if(reductions > 0, do: unseen / reductions, else: 0.0), 0.0),
      estimated?: Enum.any?(works, & &1.estimated?)
    }
  end

  # Work from several nodes in the same few seconds, as one.
  def merge_work([work]), do: work

  def merge_work(works) do
    kinds =
      works
      |> Enum.flat_map(& &1.kinds)
      |> Enum.group_by(& &1.kind)
      |> Enum.map(fn {kind, list} ->
        %{
          kind: kind,
          reductions: list |> Enum.map(& &1.reductions) |> Enum.sum(),
          processes: list |> Enum.map(& &1.processes) |> Enum.sum()
        }
      end)
      |> Enum.sort_by(&(-&1.reductions))

    %{
      milliseconds: works |> Enum.map(& &1.milliseconds) |> Enum.max(),
      reductions: works |> Enum.map(& &1.reductions) |> Enum.sum(),
      kinds: Enum.take(kinds, @kinds),
      rest:
        (works |> Enum.map(& &1.rest) |> Enum.sum()) +
          (kinds |> Enum.drop(@kinds) |> Enum.map(& &1.reductions) |> Enum.sum()),
      unseen: works |> Enum.map(& &1.unseen) |> Enum.sum(),
      estimated?: Enum.any?(works, & &1.estimated?)
    }
  end

  ## Schedulers

  # The average share of each state over the seconds that had one.
  def schedulers(samples) do
    case for %{schedulers: %{} = shares} <- samples, do: shares do
      [] ->
        nil

      list ->
        list
        |> Enum.reduce(%{}, fn shares, acc ->
          Map.merge(acc, shares, fn _state, a, b -> a + b end)
        end)
        |> Map.new(fn {state, sum} -> {state, sum / length(list)} end)
    end
  end

  ## Queries

  # The queries that took the most time in all, from the rows the probes
  # timed them in, each with its count, rate and timings.
  # With the number of requests the app served meanwhile, each query says how
  # many times it ran per request. With callers, which of the app's own
  # functions ran it most.
  def queries(rows, duration, statements \\ [], requests \\ 0)
  def queries([], _duration, _statements, _requests), do: nil

  def queries(rows, duration, statements, requests) do
    callers =
      rows
      |> Enum.reduce(%{}, fn
        {{:caller, id, caller}, count}, acc ->
          Map.update(acc, id, {caller, count}, fn {top, top_count} ->
            if count > top_count, do: {caller, count}, else: {top, top_count}
          end)

        _row, acc ->
          acc
      end)

    postgres =
      Enum.reduce(statements || [], %{}, fn statement, acc ->
        Map.update(acc, match_key(statement.query), statement, fn other ->
          %{
            other
            | calls: other.calls + statement.calls,
              time: other.time + statement.time,
              rows: other.rows + statement.rows
          }
        end)
      end)

    texts = for {{:text, id}, text} <- rows, into: %{}, do: {id, text}
    %{metrics: metrics} = Metrics.summary(rows, duration)

    list =
      for {id, %{type: :timing} = timing} <- metrics do
        %{
          query: Map.get(texts, id, "query #{id}"),
          count: timing.count,
          rate: timing.rate,
          mean: timing.mean,
          p50: timing.p50,
          p95: timing.p95,
          max: timing.max
        }
        |> with_postgres(postgres)
        |> with_caller(callers[id])
        |> with_requests(requests)
      end

    case list do
      [] -> nil
      list -> list |> Enum.sort_by(&(-&1.count * &1.mean)) |> Enum.take(@queries)
    end
  end

  defp with_caller(query, nil), do: query
  defp with_caller(query, {caller, _count}), do: Map.put(query, :caller, caller)

  defp with_requests(query, requests) when requests > 0,
    do: Map.put(query, :per_request, query.count / requests)

  defp with_requests(query, _requests), do: query

  # Postgres's own count, mean time and rows per call for the same query.
  defp with_postgres(query, postgres) do
    case postgres[match_key(query.query)] do
      %{calls: calls, time: time, rows: rows} when calls > 0 ->
        Map.put(query, :postgres, %{calls: calls, mean: time / calls, rows: rows / calls})

      _none ->
        query
    end
  end

  # Postgres writes the values it was sent in the SQL as $1, $2 and so on,
  # numbered after the parameters, so a query matches on what's left.
  defp match_key(query), do: String.replace(query, ~r/\$\d+|\?/, "?")

  # The query whose p95 grew the most from the first step that ran it to
  # `step`, if it at least doubled and is slow enough to matter.
  @slow_query 5

  def slowest_growing(steps, step) do
    with [_ | _] = now <- step[:queries] || [],
         earlier = Enum.take_while(steps, &(&1 != step)),
         [_ | _] <- earlier do
      first =
        Enum.reduce(Enum.reverse(earlier), %{}, fn earlier_step, acc ->
          Enum.reduce(earlier_step[:queries] || [], acc, &Map.put(&2, &1.query, &1.p95))
        end)

      now
      |> Enum.flat_map(fn query ->
        case first[query.query] do
          before
          when is_number(before) and before > 0 and query.p95 >= @slow_query and
                 query.p95 >= 2 * before ->
            [{query.p95 / before, %{query: query.query, from: before, to: query.p95}}]

          _other ->
            []
        end
      end)
      |> Enum.max_by(&elem(&1, 0), fn -> nil end)
      |> case do
        nil -> nil
        {_growth, growth} -> growth
      end
    else
      _none -> nil
    end
  end

  ## Putting it in the result

  # What the run's whole server summary gets.
  def server(nil, _data), do: nil

  def server(server, data) do
    samples = for %{server: sample} <- data.timeline, do: sample
    works = for %{work: work} <- samples, do: work

    server
    |> Map.put(:schedulers, schedulers(samples))
    |> Map.put(:work, work(works))
    |> Map.put(:profile, data.profiles |> merge() |> summary())
    |> Map.put(
      :queries,
      queries(data.queries, data.duration, data[:run_statements], data[:requests] || 0)
    )
  end

  # What each step of a --find-limit run gets: what the probes saw during
  # its hold, its profile, its queries and its longest queues.
  def steps(nil, _data), do: nil

  def steps(limit, data) do
    steps =
      limit.steps
      |> Enum.with_index()
      |> Enum.map(fn {step, index} ->
        within = fn at -> at > step.from and at <= step.to + 100 end
        samples = for %{at: at, server: sample} <- data.timeline, within.(at), do: sample
        works = for %{work: work} <- samples, do: work

        queues =
          data.queues
          |> Enum.filter(&within.(&1.at))
          |> Enum.sort_by(&(-&1.length))
          |> Enum.uniq_by(& &1.process)
          |> Enum.take(5)

        profile = data.windows |> Map.get(index, []) |> merge() |> summary()

        marks = Map.get(data.marks, index, [])
        requests = marks |> Enum.map(&Map.get(&1, :requests, 0)) |> Enum.sum()

        queries =
          marks
          |> Enum.map(& &1.queries)
          |> Metrics.merge()
          |> queries(
            step.to - step.from,
            Map.get(data[:statements] || %{}, index, []),
            requests
          )

        step
        |> Map.put(:schedulers, schedulers(samples))
        |> Map.put(:work, work(works))
        |> Map.put(:queues, queues)
        |> Map.put(:profile, profile)
        |> Map.put(:queries, queries)
      end)

    %{
      limit
      | steps: steps,
        failed:
          limit.failed && Enum.find(steps, &(&1.target == limit.failed.target and not &1.passed?))
    }
  end
end
