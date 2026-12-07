defmodule Stampede.Chaos do
  @moduledoc false

  # Breaks something in the app on purpose during a run, and says what that
  # did to the users: dropped connections, errors, how long they took to
  # rejoin, messages they lost or missed, and how long until the app was
  # back to how it was before. Actions run on the app's nodes through the
  # probe, and only when the run asks for them, never from a scenario alone.

  alias Stampede.{Metrics, Plan}

  @actions [:kill, :kill_kind, :suspend, :split, :kill_node, :stop_node, :run]
  @options [:at, :on, :for, :count | @actions]

  # How long after an action its effects are counted, unless the next one
  # comes first.
  @window 120_000
  # How long before an action the run is taken as how it was.
  @before 30_000
  # Seconds in a row the run must look as before to count as recovered.
  @steady 3

  @doc false
  def window, do: @window

  @doc false
  def before, do: @before

  # The actions to take, in the order they come, checked against the nodes
  # probed. `given` is what the run was started with: `true` takes the
  # scenario's own actions, a list takes those, and without it the
  # scenario's are skipped.
  def new!(nil, _scenario, _probes), do: []
  def new!(false, _scenario, _probes), do: []
  def new!(true, scenario, probes), do: new!(scenario || [], nil, probes)

  def new!(actions, _scenario, probes) when is_list(actions) do
    probes = List.wrap(probes)

    actions
    |> Enum.with_index()
    |> Enum.map(fn {action, index} -> action!(action, index, probes) end)
    |> Enum.sort_by(&{&1.at, &1.index})
  end

  def new!(other, _scenario, _probes) do
    raise ArgumentError,
          "expected :chaos to be true or a list of actions, got: #{inspect(other)}"
  end

  defp action!(action, index, probes) when is_list(action) do
    if not Keyword.keyword?(action) do
      raise ArgumentError,
            "expected each chaos action to be a keyword list, got: #{inspect(action)}"
    end

    action = Keyword.validate!(action, @options)

    kind =
      case Enum.filter(@actions, &Keyword.has_key?(action, &1)) do
        [kind] ->
          kind

        _none_or_many ->
          raise ArgumentError,
                "expected each chaos action to have one of #{inspect(@actions)}, got: " <>
                  inspect(action)
      end

    at =
      case action[:at] do
        nil -> raise ArgumentError, "expected the chaos action #{inspect(action)} to have :at"
        at -> Plan.milliseconds!(at)
      end

    target = action[kind]
    base = %{index: index, at: at, kind: kind, target: target, on: [], for: nil, count: nil}
    action = check!(kind, target, action, base, probes)
    Map.put(action, :description, describe(action))
  end

  defp action!(other, _index, _probes) do
    raise ArgumentError, "expected each chaos action to be a keyword list, got: #{inspect(other)}"
  end

  defp check!(kind, name, opts, action, probes) when kind in [:kill, :suspend] do
    if not (is_atom(name) or match?({:global, _}, name)) do
      raise ArgumentError,
            "expected #{inspect(kind)} to be a registered name, or {:global, name}, got: " <>
              inspect(name)
    end

    duration = if kind == :suspend, do: duration!(opts, kind)
    %{action | on: on!(opts, probes), for: duration}
  end

  defp check!(:kill_kind, kind, opts, action, probes) do
    if not is_binary(kind) do
      raise ArgumentError,
            "expected :kill_kind to be a kind of process as the probe names it, such as " <>
              ~s("MyAppWeb.RoomChannel.join/3", got: #{inspect(kind)})
    end

    count = Keyword.get(opts, :count, 1)

    if not (is_integer(count) and count > 0) do
      raise ArgumentError, "expected :count to be a positive integer, got: #{inspect(count)}"
    end

    %{action | on: on!(opts, probes), count: count}
  end

  defp check!(:split, target, opts, action, probes) do
    case target do
      {a, b} when is_atom(a) and is_atom(b) and a != b ->
        for node <- [a, b], node not in probes do
          raise ArgumentError, "expected #{node}, which :split cuts off, to be probed"
        end

        %{action | on: [a, b], for: duration!(opts, :split)}

      other ->
        raise ArgumentError,
              "expected :split to be two of the app's nodes, as {node, node}, got: " <>
                inspect(other)
    end
  end

  # A node is only taken down when it's named, and probed, so it can't be
  # this one or one running VUs by mistake.
  defp check!(kind, node, _opts, action, probes) when kind in [:kill_node, :stop_node] do
    cond do
      not is_atom(node) or node in [nil, true, false] ->
        raise ArgumentError, "expected #{inspect(kind)} to name a node, got: #{inspect(node)}"

      node == node() ->
        raise ArgumentError, "expected #{inspect(kind)} to name the app's node, not this one"

      node not in probes ->
        raise ArgumentError,
              "expected #{node}, which #{inspect(kind)} takes down, to be one of the nodes probed"

      true ->
        %{action | on: [node]}
    end
  end

  defp check!(:run, command, _opts, action, _probes) do
    if not (is_binary(command) and command != "") do
      raise ArgumentError, "expected :run to be a shell command, got: #{inspect(command)}"
    end

    action
  end

  defp on!(opts, probes) do
    nodes = opts |> Keyword.get(:on, probes) |> List.wrap()

    cond do
      nodes == [] ->
        raise ArgumentError, "expected chaos actions on the app's processes to come with :probe"

      Enum.any?(nodes, &(&1 not in probes)) ->
        raise ArgumentError,
              "expected the nodes in :on to be probed, got: #{inspect(nodes)}, probing: " <>
                inspect(probes)

      true ->
        nodes
    end
  end

  defp duration!(opts, kind) do
    case opts[:for] do
      nil -> raise ArgumentError, "expected #{inspect(kind)} to come with :for, how long it lasts"
      duration -> Plan.milliseconds!(duration)
    end
  end

  defp describe(%{kind: :kill, target: name, on: on}), do: "kill #{name(name)} on #{nodes(on)}"

  defp describe(%{kind: :kill_kind, target: kind, count: count, on: on}),
    do: "kill #{count} #{kind} #{if count == 1, do: "process", else: "processes"} on #{nodes(on)}"

  defp describe(%{kind: :suspend, target: name, for: duration, on: on}),
    do: "suspend #{name(name)} for #{seconds(duration)} on #{nodes(on)}"

  defp describe(%{kind: :split, target: {a, b}, for: duration}),
    do: "split #{a} from #{b} for #{seconds(duration)}"

  defp describe(%{kind: :kill_node, target: node}), do: "kill node #{node}"
  defp describe(%{kind: :stop_node, target: node}), do: "stop node #{node}"
  defp describe(%{kind: :run, target: command}), do: "run `#{command}`"

  defp name({:global, name}), do: "{:global, #{inspect(name)}}"
  defp name(name), do: inspect(name)

  defp nodes(nodes), do: Enum.join(nodes, ", ")

  defp seconds(milliseconds) when rem(milliseconds, 1_000) == 0,
    do: "#{div(milliseconds, 1_000)}s"

  defp seconds(milliseconds), do: "#{milliseconds}ms"

  ## Taking them

  # Takes an action, and returns whether it worked and what it did.
  def run(%{kind: kind, target: target, on: on} = action)
      when kind in [:kill, :kill_kind, :suspend] do
    outcomes =
      for node <- on do
        args =
          case kind do
            :kill -> [target]
            :kill_kind -> [target, action.count]
            :suspend -> [target, action.for]
          end

        {node, call(node, kind, args)}
      end

    outcome(outcomes)
  end

  def run(%{kind: :split, target: {a, b}, for: duration}) do
    outcome([{a, call(a, :split, [b, duration])}, {b, call(b, :split, [a, duration])}])
  end

  def run(%{kind: :kill_node, target: node}) do
    :erpc.cast(node, :erlang, :halt, [137])
    %{ok?: true, detail: "halted #{node}"}
  end

  def run(%{kind: :stop_node, target: node}) do
    :erpc.cast(node, :init, :stop, [])
    %{ok?: true, detail: "asked #{node} to stop"}
  end

  def run(%{kind: :run, target: command}) do
    {output, status} = System.cmd("sh", ["-c", command], stderr_to_stdout: true)

    last =
      output
      |> String.split("\n", trim: true)
      |> List.last()
      |> Kernel.||("")
      |> String.slice(0, 200)

    %{
      ok?: status == 0,
      detail: "exit status #{status}#{if last != "", do: ": " <> last, else: ""}"
    }
  rescue
    error -> %{ok?: false, detail: Exception.message(error)}
  end

  defp call(node, function, args) do
    :erpc.call(node, Stampede.Probe.Chaos, function, args, 10_000)
  catch
    kind, reason -> {:error, Exception.format_banner(kind, reason) |> String.slice(0, 200)}
  end

  defp outcome(outcomes) do
    detail =
      Enum.map_join(outcomes, "; ", fn
        {node, {:ok, detail}} -> "#{detail} on #{node}"
        {node, {:error, detail}} -> "#{detail} on #{node}"
      end)

    %{ok?: Enum.any?(outcomes, &match?({_node, {:ok, _}}, &1)), detail: detail}
  end

  ## What each did

  # What happened to the users after each action: over the window from it,
  # and against the seconds just before it. `windows` has the rows of each
  # action's window and of the time before it, as the run collected them.
  def effects(taken, timeline, metric, messages \\ []) do
    for action <- taken do
      # The rows of a window only count errors, and the messages are the run's.
      window =
        action.rows
        |> Map.to_list()
        |> Kernel.++(messages)
        |> Metrics.summary(max(action.seconds, 1) * 1_000)

      before = action.before_rows |> Metrics.summary(max(action.before_seconds, 1) * 1_000)
      count = fn summary, name -> get_in(summary.metrics, [name, :count]) || 0 end

      rejoin =
        case window.metrics["channel.rejoin"] || window.metrics["ws.reconnect"] do
          %{count: count, p50: p50, p95: p95, max: max} ->
            %{count: count, p50: p50, p95: p95, max: max}

          nil ->
            nil
        end

      before_p95 = get_in(before.metrics, [metric, :p95])
      before_seconds = max(action.before_seconds, 1)

      before_rates = %{
        errors: count.(before, "iteration.errors") / before_seconds,
        undelivered:
          (count.(before, "delivery.lost") + count.(before, "delivery.missed")) / before_seconds,
        work: count.(before, metric) / before_seconds
      }

      %{
        at: action.at,
        kind: Atom.to_string(action.kind),
        action: action.description,
        ok?: action.outcome.ok?,
        detail: action.outcome.detail,
        seconds: action.seconds,
        metric: metric,
        before: before_p95,
        after: get_in(window.metrics, [metric, :p95]),
        disconnects: count.(window, "ws.disconnects"),
        errors: count.(window, "iteration.errors"),
        error_kinds: Enum.take(window.errors, 3),
        rejoin: rejoin,
        lost: count.(window, "delivery.lost"),
        missed: count.(window, "delivery.missed"),
        recovered_in: recovered_in(action, timeline, metric, before_p95, before_rates)
      }
    end
  end

  # How long after the action the run looked as it did before, for a few
  # seconds in a row: as few errors, as few messages lost or missed, its
  # main timing about as fast, and at least half as much of it done. Without
  # that last one, an app that never came back looks recovered as soon as
  # its users are all waiting to try again, as nothing fails meanwhile. Lost
  # messages are only seen once the sender's next one arrives, so a split
  # shows them when it's over.
  defp recovered_in(action, timeline, metric, before_p95, before) do
    # An action that lasts a while isn't over before its time is up.
    over = action.at + (action[:for] || 0)

    seconds =
      Enum.filter(timeline, fn point ->
        point.at > over and point.at <= action.at + action.seconds * 1_000 + 100
      end)

    steady? = fn point ->
      rate = fn name -> get_in(point.metrics, [name, :rate]) || 0 end
      errors = rate.("iteration.errors")
      undelivered = rate.("delivery.lost") + rate.("delivery.missed")
      p95 = get_in(point.metrics, [metric, :p95])

      errors <= before.errors * 1.5 + 1 and undelivered <= before.undelivered * 1.5 + 1 and
        (p95 == nil or before_p95 == nil or p95 <= max(before_p95 * 1.5, before_p95 + 10))
    end

    # Over the seconds together, as a run with little load has seconds
    # without any.
    working? = fn points ->
      done = points |> Enum.map(&(get_in(&1.metrics, [metric, :count]) || 0)) |> Enum.sum()
      done >= before.work * @steady * 0.5
    end

    seconds
    |> Enum.chunk_every(@steady, 1, :discard)
    |> Enum.find(&(Enum.all?(&1, steady?) and working?.(&1)))
    |> case do
      nil -> nil
      [first | _] -> max(first.at - 1_000 - action.at, 0)
    end
  end
end
