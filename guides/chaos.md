# Breaking things on purpose

A load test tells you how your app does when everything works. Users find out
what happens when something doesn't: a node goes down, two nodes lose sight of
each other, a busy process crashes. With chaos actions, Stampede does that to
your app while it's under load, and says what the users saw: dropped
connections, errors, how long they took to join again, messages they lost or
missed, and how long until the app was back to how it was before.

Chaos runs through the [probe](probe.md), so the app's nodes need to be
probed, and it's only ever done when you ask for it with `--chaos`.

## An example

This scenario has users chatting in rooms on two clustered nodes, half on
each. It's from [the bench](https://github.com/mandar1045/stampede/tree/main/bench/inside),
which has the app too:

```elixir
defmodule Postapp.Load.Chat do
  use Stampede.Scenario

  @ports [4100, 4101]

  @impl true
  def options do
    [
      vus: 200,
      duration: [second: 110],
      chaos: [
        [at: [second: 20], split: {:"app@127.0.0.1", :"app2@127.0.0.1"}, for: [second: 15]],
        [at: [second: 50], kill: Postapp.PubSub.PIDPartition0, on: :"app@127.0.0.1"],
        [at: [second: 80], kill_node: :"app2@127.0.0.1"]
      ]
    ]
  end

  # Half the users are on each node. When theirs is down, they go to the
  # other one, as a load balancer would send them.
  @impl true
  def run(vu) do
    # Every room has users on both nodes.
    room = "room:#{rem(div(vu.id, 2), 10)}"
    socket = connect(Enum.at(@ports, rem(vu.id, 2)))
    {:ok, _reply} = Stampede.Channels.join(socket, room)
    chat(socket, room)
  end

  defp connect(port) do
    case Stampede.Channels.connect("ws://127.0.0.1:#{port}/socket/websocket") do
      {:ok, socket} ->
        socket

      {:error, _reason} ->
        [other] = @ports -- [port]
        {:ok, socket} = Stampede.Channels.connect("ws://127.0.0.1:#{other}/socket/websocket")
        socket
    end
  end

  defp chat(socket, room) do
    {:ok, _reply} = Stampede.Channels.push(socket, room, "shout", %{body: "hi"}, track: true)
    Process.sleep(1_000)
    chat(socket, room)
  end
end
```

The messages are tracked, so the [delivery check](delivery.md) counts those
that never arrived. A push that fails ends the iteration, and the next one
connects and joins again, which Stampede times as `channel.rejoin`.

Run it with the probe on both nodes, and `--chaos`:

```console
$ elixir --name loader@127.0.0.1 --cookie secret -S mix stampede.run loadtest/chat.exs \
    --probe app@127.0.0.1,app2@127.0.0.1 --chaos
```

Each action is printed as it's taken, and the summary says what each did:

```
  chaos
      20.3s  split app@127.0.0.1 from app2@127.0.0.1 for 15s: disconnected from app2@127.0.0.1 on app@127.0.0.1; disconnected from app@127.0.0.1 on app2@127.0.0.1
             29,880 lost, 0 missed while away, no errors, delivery.latency p95 7.56ms before, 2.78ms after, back to before in 16.2s
      50.7s  kill Postapp.PubSub.PIDPartition0 on app@127.0.0.1: killed #PID<0.989.0> on app@127.0.0.1
             rejoined in 694.12ms at p95 (max 708.14ms), 755 lost, 1,094 missed while away, 51 errors (51x ** (MatchError) no match of right hand side value: {:error, %{"reason" => "unmatched topic...), delivery.latency p95 2.78ms before, 2.89ms after, back to before in 1.0s
      80.1s  kill node app2@127.0.0.1: halted app2@127.0.0.1
             100 connections dropped, rejoined in 421.00ms at p95 (max 421.00ms), 0 lost, 1,357 missed while away, 100 errors (100x ** (MatchError) no match of right hand side value: {:error, %{"reason" => "unmatched topic...), delivery.latency p95 2.89ms before, 2.72ms after, back to before in 2.0s
```

While the nodes were split, nobody saw an error and every connection stayed
up, yet 29,880 messages between the two halves of each room never arrived.
That's the kind of thing a load test that only counts errors would call a
success. Killing one partition of the PubSub's registry took the 51 channels
registered in it down with it. Killing a node dropped its 100 connections,
and its users were back on the other node in 0.42s.

The HTML report has a table of the same, and marks each action on every
chart, so you can see what the latency, the messages and the server did
around it.

## The actions

Each action is a keyword list with `:at`, when to take it, as a time into the
run, and one of these:

| Action | What it does |
|---|---|
| `kill: name` | Kills the process registered as `name`, or `{:global, name}`, as `kill -9` would a program. Its supervisor, if it has one, decides what happens next |
| `kill_kind: kind, count: n` | Kills `n` processes of a kind, picked at random, 1 by default. Kinds are named as in the probe's "work by kind of process", such as `"MyAppWeb.RoomChannel.join/3"` for a channel's processes |
| `suspend: name, for: duration` | Suspends the process, so it does nothing and messages pile up for it, then resumes it. Calls to it time out meanwhile |
| `split: {node, node}, for: duration` | Disconnects two of the app's nodes, and keeps them from connecting again until the time is up, then connects them |
| `kill_node: node` | Halts the node, as a crash would |
| `stop_node: node` | Stops the node the way `System.stop/0` does, as a deploy would |
| `run: "command"` | Runs a shell command on the load test's machine, for anything else, such as restarting a container |

`kill`, `kill_kind` and `suspend` act on every node probed, or those given
with `:on`. Durations are milliseconds or anything `Kernel.to_timeout/1`
takes.

What each does, exactly:

  * `kill` sends `Process.exit(pid, :kill)`, and says when the process was a
    supervisor, as that's not something that happens by itself. See below.
  * `suspend` calls `:erlang.suspend_process/1`, from a process on the app's
    node that resumes it when the time is up. If that process goes away, the
    VM resumes it too.
  * `split` sets the cookie each node uses for the other to one the other
    won't accept, and disconnects them. Neither can reconnect until both put
    the cookie back, when the time is up. It's done by a process on each
    node, so it's undone even if the load test goes away.
  * `kill_node` calls `:erlang.halt(137)` on the node, and `stop_node`
    calls `:init.stop/0`.

## What it measures

For each action, Stampede counts what happened from the action until the
next one, or for two minutes, against the 30 seconds before it:

  * connections dropped, from `ws.disconnects`
  * errors, from `iteration.errors`, with the most common kinds
  * how long users took to join again, from `channel.rejoin`
  * messages lost while users stayed connected, and missed while they
    weren't, when messages are tracked
  * the main timing before and after it: `delivery.latency` when messages
    are tracked, or else the timing a threshold judges, or the most telling
    one the run has
  * how long until the run looked as it did before, for 3 seconds in a row:
    as few errors and as few messages lost or missed per second, and the
    main timing at most 50% or 10ms slower. For actions that last a while,
    such as a split, that's counted from when they started, but looked for
    only once they're over, as messages lost during a split only show when
    the sender's next one gets through

The result has them as `:chaos`, one map per action, in the JSON too.

## Keeping it safe

  * A scenario's chaos actions are only taken when the run asks for them,
    with `--chaos` or `chaos: true`. Without it, they're skipped, with a
    note. Running someone else's scenario never breaks your app by surprise.
  * Actions on processes and nodes need the probe on those nodes.
  * A node is only taken down when it's named, and probed, and it can't be
    the node running the load test.
  * The summary says exactly what was done, to which process, on which node.
  * Chaos doesn't combine with `--find-limit`, as it's meant for a set load.

The load test connects to the app's nodes as a hidden node, so it isn't part
of their cluster. That matters for a split: the app's `:global` keeps its
nodes in one piece by disconnecting nodes that can't see each other, and it
would act on the load test too if it were part of the cluster.

## What to look for

| What you see | What it usually means |
|---|---|
| Messages lost during a split, with no errors | Broadcasts only reach the nodes that are connected. Users on either side don't know they're missing messages until something else tells them |
| A process kill takes channels down with it | The channels were linked to it, as they are to the PubSub's registry. Users have to join again |
| A process kill takes the whole node down | Its supervisor couldn't start it again. Killing `MyApp.PubSub` did that to two fresh Phoenix apps, within milliseconds. See below |
| Rejoins slow after a node goes down | The remaining nodes take all its users at once. Size for the load of the node you lose |
| Missed messages after a rejoin | Users don't get what was sent while they were away. If they need it, the app has to send it again when they join |
| Not back to before within two minutes | Something didn't recover by itself |

## Killing a supervisor

`MyApp.PubSub` is the name of the PubSub's `Registry`, which is a
supervisor, and in fresh Phoenix apps on Elixir 1.18 and 1.20, killing it
took the whole app down, every time, with or without load. Its partitions trap exits, so they outlive it by a millisecond or
so, and its own supervisor starts it again at once. The new partitions find
their names still taken, so each restart fails, the supervisors above it
give up one after another, and the application stops. With
`Process.exit(pid, :shutdown)` instead, it's started again as it should be.

Supervisors don't die like that by themselves: they stop when their children
crash too often, after stopping their children. So a `kill` of a supervisor
says so in the summary, as "killed the supervisor #PID<...>", and what
followed is probably not something your users would see. To break the PubSub
as it could break in production, kill one of its partitions,
`MyApp.PubSub.PIDPartition0`, which takes the channels subscribed through it
down with it, or kill the channels themselves with `kill_kind`.
