# Stampede 1.5 on Supabase Realtime

The new features of 1.5, the delivery check, the probe's profiler, chaos and
crowd recording, tried on a real Phoenix system rather than an app written
for them: [Supabase Realtime](https://github.com/supabase/realtime), as two
dev nodes in a cluster on my laptop. It found five bugs in Stampede, all
fixed, and they're at the end.

This is the open source server, from a checkout of its repository
(2.186.4, `ca87566`), in dev mode, on Elixir 1.19.5 and OTP 28. None of it
ran on Supabase's hosted service, and it isn't a measure of that service.

  * [`setup.sh`](setup.sh) clones Realtime into `realtime/`, gives it
    databases of its own on ports 55442 and 55443, under their own compose
    projects, so it leaves any other checkout alone, and a tenant called
    `stampede`. It raises that tenant's limits, which protect a shared
    service, and nothing else.
  * [`node.sh`](node.sh) starts one node. The nodes find each other through
    the database they share, as Realtime's do in production.
  * [`lib/realtime_bench.ex`](lib/realtime_bench.ex) connects and joins the
    way `realtime-js` does, with an API key and an access token. Odd users go
    to rtA, on port 4000, and even ones to rtB, on 4001, so every room has
    people on both nodes, and half of each room's messages cross the
    cluster. Each user sends a broadcast every 1 to 2 seconds, which
    everyone in the room hears, itself too, and waits for its own.
  * [`results/`](results/) has what each run printed, its JSON and its HTML
    report.

The load test ran on Elixir 1.20.4, on the same laptop, an i5-13420H with
12 threads, with nothing pinned: the two nodes and the load test shared it.

## Running it

```console
$ ./setup.sh
$ ./node.sh rtA 4000      # in one terminal
$ ./node.sh rtB 4001      # in another
$ mix deps.get
$ elixir --name loader@127.0.0.1 --cookie stampede-rt -S mix stampede.run loadtest/rooms.exs \
    --probe rtA@127.0.0.1,rtB@127.0.0.1 --profile --profile-for 20s
```

To stop and remove the databases:

```console
$ COMPOSE_PROJECT_NAME=tenant-stampede docker compose -f realtime/compose.tenant-db.yml down -v
$ COMPOSE_PROJECT_NAME=stampede-realtime-db docker compose -f realtime/compose.realtime-db.yml down -v
```

## Every message, across the cluster

[`loadtest/rooms.exs`](loadtest/rooms.exs): 1,000 users in rooms of 20,
ramped up over 20 seconds and held for 60, with the probe on both nodes and
a 20-second profile halfway through.

| | |
|---|---|
| Tracked messages received | 1,077,111, about 11,300 a second |
| Lost, duplicated, out of order | 0, 0, 0 |
| Delivery latency | p50 1.30ms, p95 3.07ms, p99 4.68ms |
| Join | p95 6.44ms, the server's own 4.58ms |
| Server | 12% busy at its busiest, 0.51 GB, 3,922 processes |

Frames are JSON, so the check's marker rides at the top of each broadcast's
payload, and Realtime passes it on as it was sent. With the binary
broadcasts of protocol 2.0.0, Realtime sends only the inner payload on, and
the marker would have to go in there.

### What the profile found

The run profiled both nodes for 20 seconds, halfway through. Most of the
work is spread over 1,000 channel processes and 1,000 connections, each
busy for a moment at a time, so the busiest processes it caught running
were mostly one that does a lot at once:

```
where the busiest processes were, from 2 profiles, 91 samples of up to 30 processes:
   58%  :erlang.port_control/3, called from anonymous fn/1 in Realtime.DistributedMetrics.info/0 (lib/realtime/monitoring/distributed_metrics.ex:21)
   28%  :erlang.port_info/2, called from anonymous fn/1 in Realtime.DistributedMetrics.info/0 (lib/realtime/monitoring/distributed_metrics.ex:21)
    6%  Realtime.DistributedMetrics.info/0 (lib/realtime/monitoring/distributed_metrics.ex:26)
```

That's a metric Realtime polls every 5 seconds, by default, for the
traffic between its nodes. To find the socket to each node, it goes
through every port on the node and asks each TCP socket for its name and
address. Every user's connection is one of them. Timed on rtA, as the
median of 20 calls, with
[`results/distributed-metrics.exs`](results/distributed-metrics.exs):

| | TCP ports | `DistributedMetrics.info/0` |
|---|---:|---:|
| No users | 1,291 | 0.98ms |
| 1,000 users, 500 on rtA | 2,001 | 4.81ms |

`:erlang.system_info(:dist_ctrl)` gives the socket of each connected node
directly, in under a microsecond. At this size it doesn't matter: a few
milliseconds every 5 seconds. It grows with the users on a node, though,
and the 50,000 a node held [on AWS](../../guides/supabase_realtime.md)
would be about 100 times as many sockets to go through. I didn't measure
that.

Most of the sockets with no users are dev mode's. After these runs, 1,471
of rtA's 1,493 TCP sockets were no longer connected, and 1,467 of those
belonged to `Phoenix.CodeReloader.Server`
([`results/unconnected-sockets.txt`](results/unconnected-sockets.txt)).
The number grew with each run. A release doesn't run the code reloader, so
it wouldn't hold them. The code reloader is also why
`Phoenix.CodeReloader.Server` did 15% of the work by kind of process.

A 5-second profile, in [`results/rooms-5s-profile`](results/rooms-5s-profile),
caught 25 samples, and put the same function on top, at 79%, with Jason
encoding each broadcast for each listener, in
`RealtimeWeb.Socket.V2Serializer.fastlane!/1`, at 3%.

## Hurting the cluster

[`loadtest/chaos.exs`](loadtest/chaos.exs): 400 users in rooms of 20 for
110 seconds, while three things happen to the cluster. The users behave as
`realtime-js` does: a second after their channel crashes they join it
again, and when their connection drops they connect again.

| At | What | Lost | Missed while away | Rejoined, p95 | Errors |
|---:|---|---:|---:|---:|---:|
| 25s | rtA and rtB split for 15 seconds | 40,130 | 0 | | 0 |
| 60s | 20 channel processes killed on each node | 688 | 928 | 2.55s | 0 |
| 85s | `Realtime.PubSub.PIDPartition0` killed on rtA | 260 | 575 | 2.60s | 0 |

Over the whole run, 590,611 tracked messages arrived, with no duplicates
and none out of order.

  * **The split lost every message that had to cross it, and nobody could
    tell.** No user was disconnected and none saw an error. 400 users each
    sending about 0.67 messages a second, each heard by the 10 people in its
    room on the other node, for 15 seconds, is about 40,000 messages, and
    40,130 were lost. Realtime sends broadcasts to other nodes over gen_rpc,
    its own TCP connections, and not Erlang distribution, but it still only
    sends them to nodes it's connected to. Delivery was back 2.3 seconds
    after the split ended. Broadcasts promise at most once, so this is what
    they're meant to do, but it shows what a split costs, and that nothing
    else would have said so.
  * **A killed channel process tells its user straight away.** Realtime
    sends `phx_error`, and the users joined again 1.5 seconds later at the
    median: the second they wait, and the rest of the pause before their
    next message. The 688 lost are about one message from each of those 40
    users, which the other 19 in its room never heard: the one it sent to
    the dead channel, before waiting for it told it the channel was gone.
  * **Killing one of the PubSub's partitions dropped 23 whole
    connections**, not just their channels. A `Registry` links whoever
    registers in it to the partition, so Realtime's connection processes
    go down with it. They connected again, and the node was fine.

## Recording a crowd

[`mix stampede.crowd`](../../guides/crowd.md) on rtA, at 100%, for 40
seconds, starting 6 seconds into the ramp of 200 users of `rooms.exs`. rtA
had 100 of them.

```
72 sessions, 1610 steps, about 1.8 sessions starting a second in all
  steps per session: 22 at the median, 27 at p90
  left out 28 more that had started before the recording
  following a step costs the app about 8.4µs of CPU
  where sessions start:
    100%  join realtime:*
```

72 and 28 are the 100 users on rtA. The model is in
[`results/crowd/crowd.json`](results/crowd/crowd.json), and the scenario
written from it in [`results/crowd/generated.exs`](results/crowd/generated.exs).
[`loadtest/crowd.exs`](loadtest/crowd.exs) is the same, with Realtime's
API key, join payload, rooms and event filled in where it said CHANGE_ME.

It replayed 108 visitors in a minute with no errors. Recording the replay
gave the pauses back, 1.2 to 1.95 seconds against the original's 1.1 to
1.95, and every session starting with a join. Sessions ended more often
in the replay, after 8.3% of messages against 4.7%, as the replay stopped
50 of its visitors partway when its minute was up. The original's ends are
the recording's end too: those users never left. A crowd that stays
connected needs a recording much longer than people stay.

## Bugs it found in Stampede

All fixed, each with a test that fails without the fix.

  * **The profiler crashed on an app with an older Elixir than the load
    test's.** The probe's code is compiled by the load test's Elixir and
    loaded on the app's node. Elixir 1.20 compiles `x in list` with a list
    known only at run time, or a long literal one, into a call to
    `Enum.__in__/2`, which 1.19 doesn't have. The probe now uses
    `:lists.member/2` and `MapSet.member?/2`, and a test checks that its
    modules call no compiler helpers. Writing that fix, the 1.20 type checker
    caught a mistake of mine in the path that samples apps with over 20,000
    processes, which no test ran. One does now.
  * **`Stampede.Channels.await/4` waited out its timeout on a channel that
    had crashed.** Realtime said so at once with `phx_error`, but a user
    waiting for its own message waited the full 10 seconds, and so did one
    that started waiting after the crash, so users joined again only after
    those 10 seconds, instead of the 2.55 at p95 above. It now returns
    `{:error, :channel_crashed}`, or `:channel_closed`, straight away, until
    the topic is joined again.
  * **Sessions already going when a recording started were recorded as
    starting mid-way.** Such a session's first step was a push, and a
    visitor walked from it has no channel to push to, so it did nothing.
    Sessions whose first step is a push, a LiveView event or a patch are now
    left out, and counted: 28 of rtA's 100 users in the recording above.
  * **`mix stampede.gen.crowd --out` into another directory wrote a model
    path that pointed nowhere**, and failed if that directory didn't exist.
  * **The generated scenario warned about `@base`** when the model had only
    channels.
