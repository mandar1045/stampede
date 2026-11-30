# Seeing inside a Phoenix app under load

This is the app and the runs behind the profiler, query attribution and
chaos in Stampede. The app has an N+1 query in it, and the first question is
whether a load test finds it, and names the query and the line of code that
runs it. The second is what users see when parts of the app break.

  * [`app/`](app/) is a fresh `mix phx.new` app (Phoenix 1.8, Ecto,
    Postgres) with 500 posts and 10 comments each. `GET /api/feed` returns
    the latest 20 posts with their comments, and loads the comments with one
    query per post. `GET /api/feed_fixed` does the same with one query for all
    of them. A chat channel, `room:*`, broadcasts what it's sent to the room.
  * [`results/`](results/) has what each run measured: the summary as
    printed, the JSON and the HTML report.

## Running it

Everything ran on one laptop with 12 cores, each part held to its own cores
with `taskset`, so they don't take each other's CPU: the app on 0 to 5,
Postgres on 6 to 8 and the load test on 9 to 11.

```console
$ docker run -d --name stampede-pg --cpuset-cpus 6-8 -e POSTGRES_PASSWORD=postgres -p 55432:5432 \
    postgres:17 -c shared_preload_libraries=pg_stat_statements
$ cd app
$ mix deps.get
$ mix ecto.create && mix ecto.migrate && mix run priv/repo/seeds.exs
$ docker exec stampede-pg psql -U postgres -d postapp_dev -c 'create extension pg_stat_statements'
$ MIX_ENV=prod mix compile
$ taskset -c 0-5 env MIX_ENV=prod DATABASE_URL=ecto://postgres:postgres@localhost:55432/postapp_dev \
    SECRET_KEY_BASE=$(mix phx.gen.secret) PHX_SERVER=true PORT=4100 \
    elixir --name app@127.0.0.1 --cookie secret -S mix phx.server
```

Then, from another terminal in `app/`:

```console
$ taskset -c 9-11 elixir --name loader@127.0.0.1 --cookie secret -S mix stampede.run \
    loadtest/feed.exs --probe app@127.0.0.1 --html feed.html --out feed.json
```

The scenario asks for the feed in a loop, and finds how many VUs keep the p95
under 100ms, adding 20 at a time.

## What it found

With the N+1, the feed held 140 VUs. The verdict of the step that failed
([`feed_output.txt`](results/feed_output.txt)):

```
  limit
    Held 140 VUs. At 160 VUs, http.request p95 was 110.23ms, over 100.00ms. The busiest
    processes spent 33% of their work in :erlang.port_command/3, called from anonymous fn/1 in
    PostappWeb.FeedController.index/2 (lib/postapp_web/controllers/feed_controller.ex:16). The
    query SELECT c0."id", c0."body", c0."post_id", c0."inserted_at", c0."updated_at" FROM
    "comments" AS c0 WHERE (c0."post_id" = $..., from anonymous fn/1 in
    PostappWeb.FeedController.index/2 (lib/postapp_web/controllers/feed_controller.ex:16), ran
    20 times per request, which is often an N+1: a query for each row, where one query for all
    of them would do. It went from 871µs to 5.94ms at p95
```

Line 16 is the `Repo.all` inside the `for`. `:erlang.port_command/3` is
where a process writes to a socket, here the query going out to Postgres, 21
times per request.

With one query for all the comments, the same machine held 220 VUs
([`feed_fixed_output.txt`](results/feed_fixed_output.txt)), 57% more, and
the verdict no longer mentions an N+1.

| | Held | Queries per request | Comments query, p95 at the first step |
|---|---:|---:|---:|
| `/api/feed`, one query per post | 140 VUs | 21 | 871µs, for 10 comments |
| `/api/feed_fixed`, one query | 220 VUs | 2 | 1.79ms, for 200 comments |

## Checked another way

The probe times queries with Ecto's telemetry, inside the app. Postgres
counts them on its own in `pg_stat_statements`, which the probe reads too. In
an earlier run of the N+1 feed, Ecto timed the comments query 1,371,280 times
and Postgres counted 1,372,200, 0.07% apart, as a query that was running when
the test ended has no telemetry yet. Postgres also said each call returned 10
rows, which is how many comments each post has, and 20 for the posts query,
the page size. The app's own count of requests (`server.http`, 68,530) times
20 posts is the 20 queries per request the verdict gives.

Postgres's own mean for the comments query was 0.025ms, while Ecto's was
2.6ms: nearly all of that was waiting for a connection from the pool of 10,
which the report shows side by side.

## What the probe costs

At a fixed 1,000 requests a second (21,000 queries a second), the app's CPU
over 40 seconds, three times each ([`cost_rate.txt`](results/cost_rate.txt)):

| | App CPU | Change |
|---|---:|---:|
| No probe | 169.6s | |
| Probe | 171.6s | +1.2% |
| Probe, profiling half the time | 175.8s | +3.6% |

So the probe's own work is about 1% of the app's CPU here, and a profile
about 5% more while it runs. Profiles last 5 seconds at the end of each
`--find-limit` step, and the step is judged without those seconds.

Run flat out with 40 VUs instead ([`cost_pinned.txt`](results/cost_pinned.txt)),
the app served 6% fewer requests a second with the probe on, and 7.5% fewer
with half the time profiled. In this app every request makes 21 queries, and
the probe times each one, so it's close to the most the probe can cost. For
the exact maximum, run `--find-limit` once without `--probe`.

## Breaking it on purpose

[`loadtest/chat.exs`](app/loadtest/chat.exs) puts 200 users in 10 chat rooms
on two of the app's nodes, clustered, half on each, every room with users on
both. Each user sends a tracked message every second, and the delivery check
counts what never arrived. When a user's node is down, it connects to the
other one, as a load balancer would send it. The scenario takes three chaos
actions, only with `--chaos`:

```console
$ NODE=app PORT=4100 ./start_node.sh
$ NODE=app2 PORT=4101 ./start_node.sh
$ elixir --name join@127.0.0.1 --cookie secret --hidden -e ':erpc.call(:"app2@127.0.0.1", Node, :connect, [:"app@127.0.0.1"])'
$ taskset -c 9-11 elixir --name loader@127.0.0.1 --cookie secret -S mix stampede.run \
    loadtest/chat.exs --probe app@127.0.0.1,app2@127.0.0.1 --chaos
```

What users saw ([`chat_chaos_output.txt`](results/chat_chaos_output.txt)):

```
  chaos
      20.3s  split app@127.0.0.1 from app2@127.0.0.1 for 15s: disconnected from app2@127.0.0.1 on app@127.0.0.1; disconnected from app@127.0.0.1 on app2@127.0.0.1
             29,880 lost, 0 missed while away, no errors, delivery.latency p95 7.56ms before, 2.78ms after, back to before in 16.2s
      50.7s  kill Postapp.PubSub.PIDPartition0 on app@127.0.0.1: killed #PID<0.989.0> on app@127.0.0.1
             rejoined in 694.12ms at p95 (max 708.14ms), 755 lost, 1,094 missed while away, 51 errors (51x ** (MatchError) no match of right hand side value: {:error, %{"reason" => "unmatched topic...), delivery.latency p95 2.78ms before, 2.89ms after, back to before in 1.0s
      80.1s  kill node app2@127.0.0.1: halted app2@127.0.0.1
             100 connections dropped, rejoined in 421.00ms at p95 (max 421.00ms), 0 lost, 1,357 missed while away, 100 errors (100x ** (MatchError) no match of right hand side value: {:error, %{"reason" => "unmatched topic...), delivery.latency p95 2.89ms before, 2.72ms after, back to before in 2.0s
```

  * While the nodes were split, no user saw an error, and every connection
    stayed up, but 29,880 messages between the two halves of each room never
    arrived. They only show once a sender's next message gets through, when
    the split is over.
  * `Postapp.PubSub.PIDPartition0` is one of the two partitions of the
    PubSub's registry. The channels registered in it went down with it, 51 of
    the node's 100, and their users joined again in under 0.7s.
  * The 100 users of the node that was killed lost their connections, and
    joined again on the other node in 0.42s at p95.

Checked against the app's own count: the users joined 351 times, 200 at the
start and 151 after the chaos, and the app's own telemetry counted 351 joins.

In an earlier run, killing `Postapp.PubSub` itself, rather than a partition,
took the whole node down within 50ms: the app exited with `shutdown`.

## Recording a crowd

[`loadtest/visitors.exs`](app/loadtest/visitors.exs) is a mix of visitors:
each reads the feed, one in three reads the fixed feed too, and one in two
joins a chat room and sends three messages. Each sends a token of its own in
the `authorization` header, as an API client would, so the recording can
tell them apart. While it ran, `mix stampede.crowd` recorded half the
sessions for 30 seconds ([`record_output.txt`](results/crowd/record_output.txt)),
and `mix stampede.gen.crowd` wrote
[`loadtest/crowd.exs`](app/loadtest/crowd.exs) from an earlier recording
of all of them.

```
505 sessions, 1118 steps, about 33.67 sessions starting a second in all
  steps per session: 2 at the median, 4 at p90
  following a step costs the app about 4.0µs of CPU
  where sessions start:
     66%  GET /api/feed
     33%  join room:*
      1%  push room:* shout
```

The model has the feed's visitors go on to the fixed feed a third of the
time, after a pause of 425ms at the median, as the scenario waited 200 to
600ms. The chats are sessions of their own, as a socket has no session or
token here. [`crowd.json`](app/loadtest/crowd.json) has no tokens in it.

The generated scenario ran against the app for 30 seconds at twice the
recorded rate, 2,116 visitors, with no errors
([`replay.json`](results/crowd/replay.json)).

At 60 visitors a second, with the recorder on and off, twice each
([`cost_output.txt`](results/crowd/cost_output.txt)), the app's CPU over 35
seconds was 65.6s and 69.9s off, 59.2s and 71.5s on, and its p95 12.97ms
both times off, 12.71ms and 13.50ms on: within the noise between runs.

