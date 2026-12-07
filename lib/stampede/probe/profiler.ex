defmodule Stampede.Probe.Profiler do
  @moduledoc false

  # Runs on the application's node, loaded there by Stampede.Probe. Samples
  # where a few busy processes are, for a short window: every few
  # milliseconds, it asks each one for its stack and its reductions. A
  # process that waits for a message answers from its receive, which says
  # nothing about where the time goes, so only answers from a process that
  # was running, or ready to run, count. Each one counts as much as the
  # work the process did since it was last asked, in reductions, as a
  # process caught just as it woke up has done little, and one caught in the
  # middle of a long computation has done a lot.
  #
  # A process woken by a message it waited for is ready to run, but it's
  # still at its receive, and what it did before it waited would count
  # there. So the samplers note the lines they found a process waiting on,
  # and an answer from one of those lines doesn't count either, from any of
  # the processes. Some waits are short, such as a port's reply inside
  # :erlang.port_command/3, and one process is rarely caught in them, but
  # among all of them, one is.
  #
  # Each process has a sampler of its own, as asking waits for the process
  # to answer. They run at normal priority: a sampler ahead of the app's
  # processes would hold them up, and catch them waiting for a scheduler.

  alias Stampede.Probe.Work

  @interval 10
  @depth 40
  @stacks 2_000

  # Samples `targets`, a list of {pid, kind}, or with `{:busiest, also}`, the
  # busiest processes it finds and `also`, for `duration` milliseconds, and sends the
  # profile to `to` as {:profiled, ref, profile}.
  def start(targets, duration, to, ref) do
    spawn(fn ->
      Process.put(:"$initial_call", {__MODULE__, :run, 2})
      Process.flag(:priority, :high)
      send(to, {:profiled, ref, run(targets, duration)})
    end)
  end

  # Before the first look at the processes, it finds the busiest itself.
  @find 200

  def run({:busiest, also}, duration) do
    started = now()
    targets = Enum.uniq_by(also ++ Work.busiest(@find), &elem(&1, 0))
    profile = run(targets, max(duration - (now() - started), 0))
    %{profile | milliseconds: now() - started}
  end

  def run(targets, duration) do
    started = now()
    deadline = started + duration
    parent = self()
    # Samples are sorted out in this process once they're in.
    Process.put(:own_apps, Work.own_apps())

    samplers =
      for {pid, kind} <- targets do
        spawn_monitor(fn ->
          Process.put(:"$initial_call", {__MODULE__, :sample, 3})
          sampled = sample(pid, deadline, %{taken: [], waits: MapSet.new(), idle: 0, last: nil})
          send(parent, {:sampled, self(), Map.put(sampled, :kind, kind)})
        end)
      end

    results =
      for {pid, monitor} <- samplers do
        receive do
          {:sampled, ^pid, result} ->
            Process.demonitor(monitor, [:flush])
            result

          {:DOWN, ^monitor, :process, ^pid, _reason} ->
            nil
        after
          # A process stuck in a long call may never answer.
          max(deadline - now(), 0) + 2_000 ->
            Process.demonitor(monitor, [:flush])
            Process.exit(pid, :kill)
            nil
        end
      end

    sampled = Enum.reject(results, &is_nil/1)
    waits = sampled |> Enum.map(& &1.waits) |> Enum.reduce(MapSet.new(), &MapSet.union/2)

    merged =
      sampled
      |> Enum.map(&fold(&1, waits))
      |> Enum.reduce(empty(), fn result, acc ->
        %{
          stacks: Map.merge(acc.stacks, result.stacks, fn _key, a, b -> a + b end),
          lines:
            Map.merge(acc.lines, result.lines, fn _frame, a, b ->
              Map.merge(a, b, fn _line, x, y -> x + y end)
            end),
          platform: MapSet.union(acc.platform, result.platform),
          own: MapSet.union(acc.own, result.own),
          running: acc.running + result.running,
          idle: acc.idle + result.idle
        }
      end)

    {kept, dropped} =
      merged.stacks |> Enum.sort_by(&(-elem(&1, 1))) |> Enum.split(@stacks)

    %{
      milliseconds: now() - started,
      processes: length(targets),
      running: merged.running,
      idle: merged.idle,
      # The reductions the samples stand for, which their shares are of.
      work: merged.stacks |> Map.values() |> Enum.sum(),
      dropped: dropped |> Enum.map(&elem(&1, 1)) |> Enum.sum(),
      stacks: kept,
      lines: Enum.map(merged.lines, fn {frame, lines} -> {frame, Enum.to_list(lines)} end),
      platform: merged.platform |> MapSet.to_list() |> Enum.sort(),
      own: merged.own |> MapSet.to_list() |> Enum.sort()
    }
  end

  defp empty do
    %{stacks: %{}, lines: %{}, platform: MapSet.new(), own: MapSet.new(), running: 0, idle: 0}
  end

  # Asking for a stack costs the process a copy of it, so it first asks
  # only whether the process is running. A waiting one's stack is only
  # asked for now and then, to learn the lines it waits on.
  @waiting_stacks 8

  defp sample(pid, deadline, acc) do
    if now() >= deadline do
      acc
    else
      case ask(pid, acc) do
        :gone ->
          acc

        acc ->
          Process.sleep(@interval)
          sample(pid, deadline, acc)
      end
    end
  end

  defp ask(pid, acc) do
    case Process.info(pid, [:status, :reductions]) do
      nil ->
        :gone

      [status: status, reductions: reductions]
      when status in [:running, :runnable, :garbage_collecting] and acc.last != nil ->
        case Process.info(pid, :current_stacktrace) do
          {:current_stacktrace, [_ | _] = stack} ->
            %{acc | taken: [{reductions - acc.last, stack} | acc.taken], last: reductions}

          _gone_or_empty ->
            %{acc | last: reductions}
        end

      [status: status, reductions: reductions] ->
        idle = if acc.last == nil, do: acc.idle, else: acc.idle + 1
        %{acc | idle: idle, waits: learn(pid, status, idle, acc.waits), last: reductions}
    end
  end

  defp learn(pid, status, idle, waits) when status in [:waiting, :suspended] do
    with 0 <- rem(idle, @waiting_stacks),
         {:current_stacktrace, [_ | _] = stack} <- Process.info(pid, :current_stacktrace) do
      MapSet.put(waits, site(stack))
    else
      _other -> waits
    end
  end

  defp learn(_pid, _status, _idle, waits), do: waits

  # The answers of a process that was running, each with the work it did
  # since the one before, past those from a line it was seen waiting on.
  defp fold(sampled, waits) do
    Enum.reduce(sampled.taken, %{empty() | idle: sampled.idle}, fn {work, stack}, acc ->
      if MapSet.member?(waits, site(stack)),
        do: %{acc | idle: acc.idle + 1},
        else: add(acc, sampled.kind, stack, work)
    end)
  end

  defp site([{module, function, arity, location} | _]) do
    {module, function, arity, location[:line]}
  end

  # Stacks are kept from the outermost call in, under what the process is,
  # along with the line each function was on, and which of them are
  # Erlang's or Elixir's, and which the app's own.
  defp add(acc, _kind, _stack, work) when work <= 0, do: %{acc | running: acc.running + 1}

  defp add(acc, kind, stack, work) do
    stack = Enum.take(stack, @depth)
    frames = stack |> Enum.reverse() |> Enum.map(&frame/1)

    {lines, platform, own} =
      stack
      |> Enum.uniq_by(&frame/1)
      |> Enum.reduce({acc.lines, acc.platform, acc.own}, fn entry, {lines, platform, own} ->
        {module, _function, _arity, location} = entry
        name = frame(entry)
        platform = if platform_module?(module), do: MapSet.put(platform, name), else: platform
        own = if own_module?(module), do: MapSet.put(own, name), else: own

        lines =
          case location[:line] do
            line when is_integer(line) ->
              at = "#{location[:file]}:#{line}"

              Map.update(
                lines,
                name,
                %{at => work},
                &Map.update(&1, at, work, fn w -> w + work end)
              )

            _none ->
              lines
          end

        {lines, platform, own}
      end)

    %{
      acc
      | stacks: Map.update(acc.stacks, [kind | frames], work, &(&1 + work)),
        lines: lines,
        platform: platform,
        own: own,
        running: acc.running + 1
    }
  end

  # Erlang/OTP's or Elixir's own, as opposed to the app's or its
  # dependencies'. Asked once per module by each sampler.
  defp platform_module?(module) do
    cached({:platform, module}, fn ->
      case :application.get_application(module) do
        {:ok, app} -> :lists.member(app, Work.platform_apps())
        # Such as :erlang, which is loaded before any application.
        :undefined -> :code.which(module) == :preloaded
      end
    end)
  end

  # The app's own, as opposed to its dependencies'.
  defp own_module?(module) do
    cached({:own, module}, fn ->
      case :application.get_application(module) do
        {:ok, app} -> :lists.member(app, Process.get(:own_apps, []))
        :undefined -> false
      end
    end)
  end

  defp cached(key, fun) do
    case Process.get(key) do
      nil ->
        value = fun.()
        Process.put(key, value)
        value

      value ->
        value
    end
  end

  defp frame({module, function, arity, _location}) when is_list(arity),
    do: Work.mfa({module, function, length(arity)})

  defp frame({module, function, arity, _location}), do: Work.mfa({module, function, arity})

  defp now, do: System.monotonic_time(:millisecond)
end
