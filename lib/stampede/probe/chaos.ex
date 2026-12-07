defmodule Stampede.Probe.Chaos do
  @moduledoc false

  # Runs on the application's node, loaded there by Stampede.Probe, and
  # called over distribution by Stampede.Chaos. Each action that lasts a
  # while is held by a process of its own on the node, which puts things
  # back when the time is up, even if the load test went away.

  alias Stampede.Probe.Work

  # Kills a registered process, as `kill -9` would a program. It says when
  # that was a supervisor, as one never dies like that by itself, and the
  # children it leaves behind can keep it from starting again: a Registry's
  # partitions hold on to their names for a millisecond or so, every restart
  # fails, and that goes all the way up to the app.
  def kill(name) do
    case whereis(name) do
      nil ->
        {:error, "#{inspect(name)} wasn't running"}

      pid ->
        what = if supervisor?(pid), do: "the supervisor ", else: ""
        Process.exit(pid, :kill)
        {:ok, "killed #{what}#{inspect(pid)}"}
    end
  end

  defp supervisor?(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> match?({:supervisor, _, _}, dictionary[:"$initial_call"])
      nil -> false
    end
  end

  # Kills up to `count` processes of a kind, as the probe names kinds, picked
  # at random.
  def kill_kind(kind, count) do
    key? = dictionary_key?()

    matching =
      for pid <- Process.list(), pid != self(), kind(pid, key?) == kind, do: pid

    killed = matching |> Enum.take_random(count)
    Enum.each(killed, &Process.exit(&1, :kill))

    case killed do
      [] -> {:error, "no #{kind} processes were running"}
      _ -> {:ok, "killed #{length(killed)} of #{length(matching)}"}
    end
  end

  # Suspends a process for `milliseconds`, so it does nothing and messages
  # pile up for it, then resumes it. The VM resumes it as well if the process
  # holding it goes away.
  def suspend(name, milliseconds) do
    case whereis(name) do
      nil ->
        {:error, "#{inspect(name)} wasn't running"}

      pid ->
        caller = self()

        spawn(fn ->
          Process.put(:"$initial_call", {Stampede.Probe, :chaos, 0})
          true = :erlang.suspend_process(pid)
          send(caller, :suspended)
          Process.sleep(milliseconds)
          :erlang.resume_process(pid)
        end)

        receive do
          :suspended -> {:ok, "suspended #{inspect(pid)}"}
        after
          5_000 -> {:error, "couldn't suspend #{inspect(pid)}"}
        end
    end
  end

  # Cuts this node off from `other` for `milliseconds`, by using a cookie
  # for it that it won't accept, so that nothing reconnects them meanwhile,
  # then puts the cookie back and reconnects. The other node does the same,
  # as neither can reach the other while it lasts.
  # Each side uses a cookie of its own, as two nodes with the same wrong
  # cookie would still agree.
  def split(other, milliseconds) do
    original = :erlang.get_cookie(other)
    :erlang.set_cookie(other, :"stampede_split_#{node()}")
    Node.disconnect(other)

    spawn(fn ->
      Process.put(:"$initial_call", {Stampede.Probe, :chaos, 0})
      Process.sleep(milliseconds)
      :erlang.set_cookie(other, original)
      reconnect(other, 25)
    end)

    {:ok, "disconnected from #{other}"}
  end

  # The other side may put its cookie back a moment later.
  defp reconnect(_other, 0), do: :ok

  defp reconnect(other, tries) do
    if :lists.member(other, Node.list(:connected)) or Node.connect(other) == true do
      :ok
    else
      Process.sleep(200)
      reconnect(other, tries - 1)
    end
  end

  defp whereis({:global, name}), do: :global.whereis_name(name) |> undefined_as_nil()
  defp whereis(name) when is_atom(name), do: Process.whereis(name)

  defp undefined_as_nil(:undefined), do: nil
  defp undefined_as_nil(pid), do: pid

  defp kind(pid, key?) do
    items = [:reductions, :message_queue_len, :registered_name, :initial_call]

    dictionary =
      if key?,
        do: [{:dictionary, :"$process_label"}, {:dictionary, :"$initial_call"}],
        else: [:dictionary]

    case Process.info(pid, items ++ dictionary) do
      nil -> nil
      info -> Work.kind(info)
    end
  end

  defp dictionary_key? do
    Process.info(self(), [{:dictionary, :"$initial_call"}])
    true
  rescue
    ArgumentError -> false
  end
end
