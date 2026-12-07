defmodule Stampede.Probe.Work do
  @moduledoc false

  # Runs on the application's node, loaded there by Stampede.Probe, so it
  # uses nothing but Elixir. In one pass over the processes, it finds which
  # kinds of process did the work, from the reductions each one used since
  # the last pass, and the longest message queues. It also reads what the
  # schedulers spent their time on, from the VM's microstate accounting.

  # Asking a process for its reductions or its queue wakes it, so on a node
  # with a process per connection, a full pass wakes them all, and costs the
  # app real CPU. Past this many, it only asks the named ones, where
  # bottlenecks usually are, such as a PubSub or a pool, and a sample of the
  # others that it keeps from pass to pass, so it knows how much each did in
  # between. Each pass swaps some of the sample for others, so processes
  # started during the run get in.
  @scan_all_up_to 20_000
  @sample 1_000
  @refresh 100
  @long_queue 100
  @queues 5
  @kinds 8
  @busiest 30

  def new do
    %{seen: %{}, total: total_reductions(), at: now(), scanned?: false, key?: dictionary_key?()}
  end

  # Returns what the processes did since the last pass, or nil after the
  # first one, the longest queues with their pids, the busiest processes, and
  # the state for the next pass.
  def scan(state) do
    count = :erlang.system_info(:process_count)
    full? = count <= @scan_all_up_to
    named = if full?, do: [], else: named()
    pids = if full?, do: Process.list(), else: Enum.uniq(named ++ sample(state.seen, named))

    {entries, seen} =
      Enum.reduce(pids, {[], %{}}, fn pid, {entries, seen} ->
        case read(pid, state) do
          {kind, reductions, queue, before} ->
            delta =
              cond do
                before != nil -> reductions - before
                # In a full pass, a process it hasn't seen started since the last one.
                full? and state.scanned? -> reductions
                true -> nil
              end

            {[{pid, kind, delta, queue} | entries], Map.put(seen, pid, {kind, reductions})}

          nil ->
            {entries, seen}
        end
      end)

    total = total_reductions()
    at = now()
    named = MapSet.new(named)

    work =
      if state.scanned?,
        do: work(entries, total - state.total, at - state.at, full?, count, named)

    queues =
      entries
      |> Enum.filter(fn {_pid, _kind, _delta, queue} -> queue >= @long_queue end)
      |> Enum.sort_by(fn {_pid, _kind, _delta, queue} -> -queue end)
      |> Enum.take(@queues)
      |> Enum.map(fn {pid, kind, _delta, queue} -> %{length: queue, process: kind, pid: pid} end)

    # The probe's own processes aren't what anyone is looking for.
    busiest =
      for(
        {pid, kind, delta, _queue} <- entries,
        is_integer(delta),
        delta > 0,
        not String.starts_with?(kind, "Stampede.Probe."),
        do: {delta, pid, kind}
      )
      |> Enum.sort(:desc)
      |> Enum.take(@busiest)
      |> Enum.map(fn {_delta, pid, kind} -> {pid, kind} end)

    {work, queues, busiest, %{state | seen: seen, total: total, at: at, scanned?: true}}
  end

  # The busiest processes over a short while, for a profile asked for
  # before a pass has found them.
  def busiest(milliseconds) do
    {_work, _queues, _busiest, state} = scan(new())
    Process.sleep(milliseconds)
    {_work, _queues, busiest, _state} = scan(state)
    busiest
  end

  @doc false
  def work(entries, reductions, milliseconds, full?, count, named) do
    known = for {pid, kind, delta, _queue} <- entries, is_integer(delta), do: {pid, kind, delta}

    # A sample stands for every process that isn't named.
    {sampled, exact} =
      Enum.split_with(known, fn {pid, _kind, _delta} ->
        not full? and not MapSet.member?(named, pid)
      end)

    scale = if sampled == [], do: 1, else: max(count - MapSet.size(named), 0) / length(sampled)

    by_kind =
      Enum.reduce(exact, %{}, fn {_pid, kind, delta}, acc -> add(acc, kind, delta, 1) end)

    by_kind =
      Enum.reduce(sampled, by_kind, fn {_pid, kind, delta}, acc ->
        add(acc, kind, delta * scale, scale)
      end)

    # Scaled up from a sample, the kinds can add up to more work than the VM
    # did, which would show shares past 100%, so they're brought back to it.
    estimate = by_kind |> Enum.map(fn {_kind, {r, _p}} -> r end) |> Enum.sum()
    fit = if estimate > reductions and reductions > 0, do: reductions / estimate, else: 1

    kinds =
      by_kind
      |> Enum.map(fn {kind, {r, processes}} ->
        %{kind: kind, reductions: round(r * fit), processes: round(processes)}
      end)
      |> Enum.sort_by(&(-&1.reductions))

    {top, rest} = Enum.split(kinds, @kinds)
    seen = kinds |> Enum.map(& &1.reductions) |> Enum.sum()

    %{
      milliseconds: milliseconds,
      reductions: reductions,
      kinds: top,
      # Kinds past the top ones, and work it didn't see, by processes that
      # came and went between two passes, or that the sample left out.
      rest: rest |> Enum.map(& &1.reductions) |> Enum.sum(),
      unseen: max(reductions - seen, 0),
      estimated?: sampled != []
    }
  end

  defp add(acc, kind, reductions, processes) do
    Map.update(acc, kind, {reductions, processes}, fn {r, p} ->
      {r + reductions, p + processes}
    end)
  end

  defp named, do: for(name <- Process.registered(), pid = Process.whereis(name), do: pid)

  defp sample(seen, named) do
    kept = for {pid, _} <- seen, not :lists.member(pid, named), do: pid
    kept = kept |> Enum.shuffle() |> Enum.drop(@refresh) |> Enum.take(@sample)
    others = Process.list() |> Enum.take_random(@sample - length(kept) + length(named))
    kept ++ others
  end

  # A process seen before only needs its numbers. One it hasn't seen also
  # needs what it is, in the same request.
  defp read(pid, %{seen: seen} = state) do
    case seen do
      %{^pid => {kind, before}} ->
        case Process.info(pid, [:reductions, :message_queue_len]) do
          [reductions: reductions, message_queue_len: queue] -> {kind, reductions, queue, before}
          nil -> nil
        end

      %{} ->
        items = [:reductions, :message_queue_len, :registered_name, :initial_call]

        dictionary =
          if state.key?,
            do: [{:dictionary, :"$process_label"}, {:dictionary, :"$initial_call"}],
            else: [:dictionary]

        case Process.info(pid, items ++ dictionary) do
          nil -> nil
          info -> {kind(info), info[:reductions], info[:message_queue_len], nil}
        end
    end
  end

  # What a process is: its registered name, the function it started as
  # according to proc_lib, which is how Phoenix names a channel's process
  # after the channel, its label, or else the function it was spawned with.
  # Labels often hold what a process works on, such as a channel's topic,
  # which would make every room a kind of its own, so they come after.
  @doc false
  def kind(info) do
    {label, initial} =
      case info do
        [_, _, _, _, {{:dictionary, :"$process_label"}, label}, {{:dictionary, _}, initial}] ->
          {label, initial}

        _ ->
          dictionary = info[:dictionary] || []
          {dictionary[:"$process_label"], dictionary[:"$initial_call"]}
      end

    cond do
      is_atom(info[:registered_name]) and info[:registered_name] not in [nil, []] ->
        inspect(info[:registered_name])

      match?({m, f, a} when is_atom(m) and is_atom(f) and is_integer(a), initial) ->
        mfa(initial)

      label not in [nil, :undefined] ->
        if is_binary(label), do: label, else: inspect(label)

      true ->
        mfa(info[:initial_call])
    end
  end

  # Erlang/OTP's and Elixir's own applications. Their path on disk can't
  # tell, as a release keeps them next to the app's own.
  @platform ~w(elixir logger eex iex mix ex_unit kernel stdlib erts compiler crypto ssl
               public_key inets asn1 sasl runtime_tools tools os_mon mnesia xmerl
               syntax_tools parsetools observer debugger et ssh eldap ftp tftp snmp
               diameter megaco eunit common_test dialyzer edoc reltool wx)a

  def platform_apps, do: @platform

  # The app's own applications are those that configure an Ecto repo or a
  # Phoenix endpoint, which its dependencies don't.
  def own_apps do
    for {app, _description, _version} <- Application.loaded_applications(),
        not :lists.member(app, @platform),
        own_app?(app),
        do: app
  end

  defp own_app?(app) do
    Application.get_env(app, :ecto_repos, []) != [] or
      Enum.any?(Application.get_all_env(app), fn {key, _value} ->
        is_atom(key) and String.ends_with?(Atom.to_string(key), "Endpoint")
      end)
  end

  @doc false
  def mfa({module, function, arity}) when is_atom(module) and is_atom(function),
    do: Exception.format_mfa(module, function, arity)

  def mfa(other), do: inspect(other)

  # Asking for one key of a process's dictionary is OTP 26.2 and later.
  defp dictionary_key? do
    Process.info(self(), [{:dictionary, :"$initial_call"}])
    true
  rescue
    ArgumentError -> false
  end

  defp total_reductions do
    {total, _since_last} = :erlang.statistics(:exact_reductions)
    total
  end

  defp now, do: System.monotonic_time(:millisecond)

  ## What the schedulers spent their time on

  # Turns on microstate accounting, and returns whether it was on already,
  # to leave it as it was, and the counters to measure from.
  def schedulers_start do
    {:erlang.system_flag(:microstate_accounting, true), schedulers_counters()}
  end

  def schedulers_stop(true), do: :ok
  def schedulers_stop(false), do: :erlang.system_flag(:microstate_accounting, false)

  # The share of the schedulers' time in each state since `before`, or nil if
  # none went by, and the counters for next time.
  def schedulers(before) do
    now = schedulers_counters()

    deltas =
      Enum.reduce(now, %{}, fn {state, time}, acc ->
        delta = time - Map.get(before, state, 0)
        Map.update(acc, group(state), delta, &(&1 + delta))
      end)

    total = deltas |> Map.values() |> Enum.sum()
    shares = if total > 0, do: Map.new(deltas, fn {group, time} -> {group, time / total} end)
    {shares, now}
  end

  defp schedulers_counters do
    case :erlang.statistics(:microstate_accounting) do
      threads when is_list(threads) ->
        for %{type: :scheduler, counters: counters} <- threads,
            {state, time} <- counters,
            reduce: %{} do
          acc -> Map.update(acc, state, time, &(&1 + time))
        end

      _off ->
        %{}
    end
  end

  # The VM's own states, in plain words. A VM built with extra states splits
  # running code into a few of them.
  defp group(state) when state in [:emulator, :bif, :nif, :ets, :send], do: :code
  defp group(state) when state in [:gc, :gc_full], do: :gc
  defp group(:port), do: :ports
  defp group(:check_io), do: :io
  defp group(:sleep), do: :sleep
  defp group(:busy_wait), do: :spinning
  defp group(_aux_other_alloc_timers), do: :other
end
