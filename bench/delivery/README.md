# Checking every message arrived

The app and the runs behind Stampede's delivery check: does every message
reach everyone in the room, once and in order, over Phoenix Channels,
LiveView's `push_event/3` and a plain WebSocket, and what does checking that
cost the load test. It's also where the CI gate's planted regression and
the PubSub kill in the chaos guide were measured.

  * [`app/`](app/) is a fresh `mix phx.new` app (Phoenix 1.8.17, LiveView
    1.2, no Ecto) with three chat rooms that do the same thing:
      * `RoomappWeb.RoomChannel`, the channel `mix phx.gen.channel` writes,
        joining any `room:*` and broadcasting what it's sent
      * `RoomappWeb.RoomLive`, the LiveView from the delivery guide, which
        passes what's said to the room with PubSub and `push_event/3`
      * `RoomappWeb.RoomSocket`, a plain `WebSock` handler that sends each
        JSON message to the room inside an envelope of its own

    It also has `GET /api/work`, CPU work of a known size, `WORK_N` terms
    hashed, for the planted regression.
  * [`results/`](results/) has what each run printed.

Everything ran on one laptop, an i5-13420H with 12 threads, with the app
held to threads 0 to 5 with `taskset` and the load test to 6 to 11.

## Running it

```console
$ cd app
$ mix deps.get
$ MIX_ENV=prod mix compile
$ MIX_ENV=prod PHX_HOST=localhost PHX_SERVER=true PORT=4000 SECRET_KEY_BASE=$(mix phx.gen.secret) \
    taskset -c 0-5 elixir --sname roomapp --cookie stampede -S mix phx.server
```

Then, from another terminal in `app/`:

```console
$ taskset -c 6-11 mix stampede.run loadtest/chat.exs
```

## Every message, over all three

[`results/rooms`](results/rooms). The chat has 2,000 users in 20 rooms of
100, each saying something 10 times, 3 to 6 seconds apart. The LiveView and
WebSocket rooms have 1,000 users in 10 rooms of 100, 2 to 4 seconds apart.
Every message is tracked.

| | Delivered | Lost | Duplicated | Out of order | Delivery p50 | p95 |
|---|---:|---:|---:|---:|---:|---:|
| Channels | 2,985,006 | 0 | 0 | 0 | 2.57ms | 8.87ms |
| LiveView `push_event/3` | 1,472,694 | 0 | 0 | 0 | 2.72ms | 8.35ms |
| Plain WebSocket | 1,470,955 | 0 | 0 | 0 | 2.23ms | 6.44ms |

## What tracking costs the load test

[`results/tracking-cost`](results/tracking-cost). The chat, three rounds of:
untracked, tracked as it was, and tracked with sockets that collect all
their garbage each time, which is how Stampede does it now. `measure.sh`
samples the load test's memory every second, and the CPU is its own
"load test busy" while all 2,000 users are on. `ab.sh` runs the rounds.

| Rounds 2 and 3 | Load test busy | Memory, holding them | Peak |
|---|---:|---:|---:|
| Untracked | 28.2% | 426 MB | 451 MB |
| Tracked, as it was | 34.9% | 631 MB | 653 MB |
| Tracked, full sweeps | 35.1% | 473 MB | 507 MB |

Checking every one of 35,000 deliveries a second cost about 7 points of the
load test's CPU, and full sweeps took 158 MB off what tracking held, for
the same CPU. A socket that tracks messages makes a new copy of what it
heard with each one, and the old copies piled up in its heap.

Round 1 is in the folder but left out of the table, as a long test ran
alongside it.

## The CI gate's planted regression

[`results/ci-gate`](results/ci-gate). `loadtest/work.exs` asks for
`/api/work` 50 times a second for 30 seconds, far below what the app can
take, so each request's time is the handler's own. The baseline is
`WORK_N=20000`, and the regressions are the same build with more work.

| | p50 | p95 | Against the baseline |
|---|---:|---:|---|
| Baseline, 20,000 | 3.68ms | 4.58ms | |
| 1.3x, 26,000 | 4.07ms | 4.97ms | pass, p95 +8.5%, under the 20% allowed |
| 3x, 60,000 | 6.70ms | 8.02ms | fail, p95 +75%, exit status 1 |

Benchee timed the function alone, with `bench/work.exs`, as a check of what
Stampede measured through HTTP. Run back to back, Benchee's function ran
faster than it does between requests, as the CPU's clock is higher when
it's busy all the time, so it pauses 19 milliseconds before each call, as
the requests do, with `PACE_MS=19`. Then the 3x change added 3.10ms at
Benchee's median, against 3.02ms at Stampede's, and the 1.3x change 0.46 to
0.52ms, against 0.39ms.

## Killing the PubSub

[`results/pubsub-kill`](results/pubsub-kill). `loadtest/pubsub_kill.exs`
has 200 users chatting, tracked, and kills `TARGET` 10 seconds in, with
the probe on:

```console
$ TARGET=Elixir.Roomapp.PubSub taskset -c 6-11 elixir --sname loader --cookie stampede \
    -S mix stampede.run loadtest/pubsub_kill.exs --probe roomapp@$(hostname -s) --chaos
```

  * `Roomapp.PubSub`, the PubSub's registry: the app stopped within
    milliseconds, and never came back. The registry's partitions trap exits,
    so they outlive it by about a millisecond, and every restart finds their
    names still taken. The [chaos guide](../../guides/chaos.md) has the
    details.
  * `Roomapp.PubSub.PIDPartition0`, one of its two partitions: the channels
    subscribed through it went down with it, their users joined again, at
    6.79s at p95, and it was back to before in 9.1s. 473 messages were lost
    to users who stayed connected, and 2,351 missed by those who weren't.
