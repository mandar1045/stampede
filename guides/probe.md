# Seeing inside your app

A load test measures your app from the outside. It can tell you that joins got
slow at 40,000 users, but not whether that was the CPU, the database or one
overloaded process. With `--probe`, Stampede watches the app from the inside
during the test, and puts both views in the same report.

Your app doesn't need any changes or dependencies. All it takes is a running
BEAM node that Stampede can connect to.

## Connecting to your app

Start the app with a node name and a cookie, then run the test from a node
with the same cookie:

```console
$ elixir --name app@127.0.0.1 --cookie secret -S mix phx.server
```

```console
$ elixir --name loader@127.0.0.1 --cookie secret -S mix stampede.run loadtest/lobby.exs --probe app@127.0.0.1
```

From code, it's an option, with one node or a list of them:

```elixir
Stampede.run(MyApp.Load.Lobby, probe: :"app@127.0.0.1")
```

A release gets its name and cookie from the environment:

```console
$ RELEASE_DISTRIBUTION=name RELEASE_NODE=app@10.0.0.5 RELEASE_COOKIE=secret bin/my_app start
```

Nodes find each other through `epmd` on port 4369, then talk on a port the VM
picks at random. Behind a firewall or in a container, fix those ports and open
them to the load test, as in the
[guide to spreading the load](distributed.md#networks-and-security).

A node that knows the cookie can run any code on your app, so only do this on
a private network, with a long random cookie. If you're probing production, be
sure that's what you want.

## What it does to your app

While the run lasts, a small agent runs on the app's node:

  * Stampede loads the agent's code onto the node, and removes it afterwards.
    If the app has Stampede as a dependency, in another version, the agent's
    code is loaded over it for the run, and the app's put back after.
  * It turns on the VM's scheduler statistics and its microstate accounting,
    and attaches telemetry handlers for Phoenix, LiveView and any Ecto repos
    it finds.
  * It raises the depth of the VM's stack traces from 8 to 40, so a profile
    reaches back to your own code, and puts it back after. Exceptions raised
    meanwhile carry longer stack traces.
  * Every second, it reads the node's numbers. Every 5 seconds, it looks at
    the processes, for which kinds did the work and for long message queues.
  * When asked to profile, it samples the stacks of the 30 busiest processes
    for a few seconds.

If the load test crashes or the network goes away, the agent stops by itself.

Watching costs a little. On a Phoenix app making 21,000 queries a second, the
app's CPU was 1.2% higher with the probe on, and 5% higher during a profile,
at the same load. Run flat out, it served 6% fewer requests a second with the
probe on, as the probe times every query, and that app makes 21 a request.
Against one Phoenix server holding hundreds of thousands of connections, the
server's CPU was about 6 points higher. If you need the exact maximum, run it
once without. The numbers are in
[the bench](https://github.com/mandar1045/stampede/tree/main/bench/inside).

## What you get

The summary gets a `server` section with the node at its busiest, and the
dashboard and the HTML report chart it second by second:

```
  server
    app@10.0.0.5 at its busiest: schedulers 87% busy, 27.85 GB of memory, 1,200,484 processes, run queue 717
```

And there are new metrics, timed by the app itself:

| Metric | What it is |
|---|---|
| `server.http` | HTTP requests, from `Plug.Telemetry` |
| `server.channel.join`, `server.channel.event` | Channel joins and events |
| `server.live.mount`, `server.live.event` | LiveView mounts and events |
| `server.ecto.query`, `server.ecto.queue` | Ecto queries, and how long they waited for a connection |

They work like any other metric, so you can set thresholds on them:

```elixir
thresholds: [{"server.ecto.queue", p95: 50}]
```

## Where the time goes

The summary also says what the app's schedulers spent their time on, and
which kinds of process did the work. This is a Phoenix app serving a JSON
feed, with 160 VUs asking for it in a loop:

```
    scheduler time: 26% running code, 5% garbage collecting, 5% in ports, 1% checking I/O, 9% other, mostly spinning while waiting for work, 54% sleeping
    work by kind of process: 98% Bandit.DelegatingHandler.init/1 (160 processes), 2% DBConnection.ConnectionPool.init/1 (2 processes)
```

The scheduler time comes from the VM's microstate accounting, every second.
"Other" is mostly schedulers spinning while they wait for work, which a busy
node stops doing. The work is the reductions each process used, by what the
process is: its registered name, or the function it started as. Phoenix
starts a channel's process as its channel's `join/3`, and a LiveView's as its
`mount/3`, so `MyAppWeb.RoomChannel.join/3` is every process of that channel.
Past 20,000 processes, it's from the named ones and a sample of the rest.

To see which functions that work went to, profile the app:

```console
$ mix stampede.run loadtest/feed.exs --probe app@127.0.0.1 --profile
```

`--profile` samples the busiest processes' stacks for 5 seconds halfway
through the run. `--profile-at 30s,2m` picks the times, and `--profile-for`
the length. A `--find-limit` run profiles the end of every step without being
asked, and judges the step without those seconds, as profiling costs the app
some CPU. `--no-profile` turns it off. The summary then says where the
busiest processes were:

```
    where the busiest processes were, from 8 profiles, 2,637 samples of up to 30 processes:
       46%  :erlang.port_command/3, called from anonymous fn/1 in PostappWeb.FeedController.index/2 (lib/postapp_web/controllers/feed_controller.ex:16)
       24%  :erlang.port_control/3, called from anonymous fn/1 in PostappWeb.FeedController.index/2 (lib/postapp_web/controllers/feed_controller.ex:16)
        8%  :logger_h_common.log/2, called from PostappWeb.FeedController.action/2 (lib/postapp_web/controllers/feed_controller.ex:1)
```

Each share is of the busiest processes' work, in reductions, by the function
they were in. When that's Erlang's or Elixir's own, or a dependency's, it
says which of your functions called it, and on which line. Here, the work was
writing to the socket to Postgres, from line 16 of the controller. The HTML
report adds the full table, with each function's share along with what it
called, and a flame graph, with your code, your dependencies and Erlang and
Elixir in their own colors.

A sample only counts when the process was running, as one waiting for a
message says nothing about where the time goes. Each counts as much as the
work the process did since the one before, and samples from a line where any
of them was seen waiting don't count, as a process that just got its message
is still there. It looks at each process every 10 milliseconds, so short
calls are often missed, and a function that runs for a while is not.

## Your queries

With an Ecto repo, every query is timed by its SQL, with its parameters left
out. Values written into the SQL itself become `?`. The summary lists the ones
that took the most time in all, and how many times each ran per request:

```
    queries that took the most time:
         4.97ms p95  5,329,209x     20 per request  SELECT c0."id", c0."body", c0."post_id", c0."inserted_at", c0."updated_at" FROM "comments"...
         5.07ms p95    266,544x    1.0 per request  SELECT p0."id", p0."title", p0."body", p0."inserted_at", p0."updated_at" FROM "posts" AS p...
```

The HTML report adds which of your functions ran each one, from the stack of
the process that ran it, sampled now and then. With the `pg_stat_statements`
extension in your database, it adds Postgres's own mean time and rows per call
for each query too, which tells the time spent in Postgres from the time spent
waiting for a connection or in the network:

```sql
create extension pg_stat_statements;
```

It needs `shared_preload_libraries = 'pg_stat_statements'` in Postgres's
settings, which many hosted Postgres services set already.

A `--find-limit` verdict names what stood out at the step that failed: one
process doing most of the work, the function the busiest processes were in, a
query that ran five times or more per request, the query that slowed down the
most since the first step, and the longest message queue. On the feed above:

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

With the comments loaded in one query, the same feed held 220 VUs.

`mix stampede.compare` shows how the busiest functions' shares and the
queries' p95 changed between two runs that probed the app, next to the
timings.

## Your database

When your app has an Ecto repo, the probe also sends how long queries waited
for a connection from the pool, every second. When that repo uses Postgres, it
reads Postgres's own statistics every second too: commits and rows written per
second, rows read, the cache hit rate, how much WAL it wrote, connections, and
what active queries are waiting on. It also reads the settings that decide how
much of the machine Postgres uses, such as `shared_buffers`, once when the run
starts.

You don't give it a database URL. The agent uses your repo's own settings to
open one connection of its own, outside your app's pool, so it doesn't take a
connection your app needs. It's closed when the run ends.

The summary gets a few more lines, and the dashboard and the HTML report chart
the pool wait, commits and writes per second, active queries and WAL written
per second:

```
    database at its busiest: 2,454 commits/s, 1,156 rows written/s, 34,000 rows read/s, 11 connections, 12.50 MB of WAL/s
    postgres settings: shared_buffers 128MB (default), effective_cache_size 4GB (default), work_mem 4MB (default), random_page_cost 4 (default), max_wal_size 1GB (default), max_connections 100 (default), synchronous_commit on (default)
    database pool of 10: queries waited up to 300.00ms for a connection
```

The settings are kept with the results, so two runs before and after tuning
Postgres say what changed between them.

When a `--find-limit` step fails, its verdict says what the database was
doing, from what it measured:

```
  limit
    Held 250 VUs. At 350 VUs, iteration.errors count was 64, over 0. Queries waited up to
    171.94ms for one of the database pool's 2 connections. Postgres was mostly busy running
    queries. The app's schedulers were only 16% busy, so the database was the limit, not the app.
```

It names the wait Postgres spent most of its time on, such as `WALWrite`,
writing its log to disk before each commit, or `DataFileRead`, reading table
data from disk, or locks held by other queries. It only says so when queries
were really waiting on it, and pool waits under 50ms aren't mentioned.

When the pool or Postgres was the limit, the verdict also says what to change,
from the settings it read:

```
    Postgres allows 100 connections, so the pool can grow past 10. Postgres still has its
    default shared_buffers (128MB), effective_cache_size (4GB), work_mem (4MB),
    random_page_cost (4) and max_wal_size (1GB), which suit a small machine, so tuning them
    may raise this limit.
```

Postgres ships with settings sized for a small machine with spinning disks.
On a bigger one, a limit found with them is often Postgres's settings rather
than its hardware, so tune them before you read it as the database's limit.

The probe connects as your app's database user, so it sees what your app's
queries are waiting on. Sessions of other database users only show their waits
to a superuser or a member of `pg_read_all_stats`. Databases other than
Postgres only get the pool wait for now.

## In LiveDashboard

If your app has Phoenix LiveDashboard, it can show the run too. Add Stampede
to the app's dependencies, in the environments where you load test it, and
its page to the dashboard's route:

```elixir
{:stampede, "~> 1.5", only: [:dev, :test]}
```

```elixir
live_dashboard "/dashboard",
  additional_pages: [stampede: Stampede.LiveDashboard]
```

A run that probes the app shows in the dashboard's Stampede tab while it runs,
with the same charts and server numbers as Stampede's own dashboard. When the
run is over, it stays there with its full results, even after the load test's
node goes away. The tab keeps the last 20 runs.

That puts the load next to everything else the dashboard shows. Watch the
Processes page sorted by message queue while the users climb, and you can see
which process falls behind first.

## Finding the bottleneck

| What you see | What it usually means |
|---|---|
| Schedulers near 100%, run queue climbing | The node is out of CPU |
| Memory climbing with users, then a crash | The node is out of memory. Work out the memory per connection, and size for it |
| One process with a long message queue | That process can't keep up, and everything waiting on it slows down |
| `server.ecto.queue` growing while `server.ecto.query` stays flat | The pool is too small, or queries hold connections too long |
| Pool waits climbing while Postgres waits on `WALWrite` | Every commit waits on the disk. A bigger pool lets more commits share a flush, and a faster disk helps too |
| Postgres mostly running queries, with few waits | The database is out of CPU, or a query needs an index |
| Postgres settings marked `(default)` on a big machine | Postgres is only using a small part of it. Size `shared_buffers`, `effective_cache_size` and `max_wal_size` for the machine, and set `random_page_cost` for an SSD |
| The app's own timings are fast, but the load test's are slow | The time is going somewhere else, such as the network, a proxy, or the load test itself |
| One process did most of the work | Everything goes through it, and a process runs on one scheduler at a time. Split its work, or keep less in it |
| A query runs many times per request | An N+1. Preload, or load them all in one query |
| Ecto's time for a query is far above Postgres's own | The query waited for a pool connection, or the network |
| Schedulers mostly "other" and sleeping, with little code running | The node isn't busy. The limit is elsewhere, such as a pool, a process or the database |

When a `--find-limit` step fails, its verdict says if the server's schedulers
ran out, if the server went down, or if the database pool or Postgres was the
limit, and warns you if the load test was the one too busy to trust.

Past 20,000 processes, the agent only checks the named processes for long
queues, plus a random sample of a thousand others. Asking a process for its
queue wakes it, and waking every connection's process would change what you're
measuring. Most real bottlenecks are named anyway, such as a PubSub or a pool.

If your app can't accept a distribution connection at all, `--probe` won't work
for now. That's on the roadmap.
