# Stampede

[![Hex version](https://img.shields.io/hexpm/v/stampede.svg)](https://hex.pm/packages/stampede)
[![CI](https://github.com/mandar1045/stampede/actions/workflows/ci.yml/badge.svg)](https://github.com/mandar1045/stampede/actions/workflows/ci.yml)
[![Docs](https://img.shields.io/badge/hex-docs-blue.svg)](https://stampede.hexdocs.pm)
[![License](https://img.shields.io/hexpm/l/stampede.svg)](https://github.com/mandar1045/stampede/blob/main/LICENSE)

Load testing for Phoenix that speaks Phoenix: Channels, LiveView, HTTP and
plain WebSockets, with scenarios written in Elixir. It load tests AI chat APIs
too, such as Ollama or vLLM.

![The dashboard following a real run, sped up, as one Phoenix server climbs to 2,000,000 users with 0 errors](https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/dashboard-2m.gif)

| What I load tested | Server | It held |
|---|---|---|
| Stock Phoenix, with Channels | 16 cores, 128 GB | **2,000,000 users** |
| Stock Phoenix, with Channels | 4 cores, 32 GB | **600,000 users** |
| A real open source Phoenix product, 100 users in each channel | 4 cores, 32 GB | **50,000 users for 10 minutes**, 80.9 million messages delivered |
| A chat app that keeps every message in Postgres, 100 million of them | 16 cores, 128 GB, with Postgres on 8 more | **40,000 users**, each one reading and writing the database |

Every run, its scripts and every number it measured are in
[`bench/million`](https://github.com/mandar1045/stampede/tree/main/bench/million).

[Quick start](#quick-start) ·
[Find your limit](#find-your-limit) ·
[Inside your app](#see-inside-your-app) ·
[Record a session](#record-a-session) ·
[Watch it anywhere](#watch-it-anywhere) ·
[Results](#what-it-has-held) ·
[Reference](#what-it-speaks) ·
[Guides](#guides)

## Why I built this

I wanted to see how a real-time Phoenix app held up with hundreds of people in
one channel. Generic load testers see a channel as just another WebSocket, so
the scripts end up building `phx_join` messages, refs and heartbeats by hand.
And "how do I load test LiveView?" keeps coming up on Elixir Forum without a
good answer.

So I wrote the tool I wanted. Stampede already knows the Channels protocol and
how a LiveView session starts, so a scenario is just what a user does. Every
virtual user (VU) is a BEAM process, so one laptop holds thousands of
connections, and when it can't, more machines join over Erlang distribution.

## Quick start

With [Igniter](https://hexdocs.pm/igniter), which also writes a first scenario
to `loadtest/home.exs`:

```console
$ mix igniter.install stampede
```

Or add it yourself, and you'll need Elixir 1.18 or newer:

```elixir
{:stampede, "~> 1.5", only: [:dev, :test]}
```

A scenario is a module with a `run/1`, which each VU calls over and over.
`mix stampede.gen.scenario Lobby --channels` writes one for you (`--live`,
`--websocket` and plain HTTP too). By hand, it looks like this:

```elixir
defmodule MyApp.Load.Lobby do
  use Stampede.Scenario

  @impl true
  def options do
    [
      stages: [{[second: 30], 500}, {[minute: 1], 500}, {[second: 10], 0}],
      thresholds: [{"channel.join", p95: 250}, {"iteration.errors", count: 0}]
    ]
  end

  @impl true
  def run(vu) do
    {:ok, socket} = Stampede.Channels.connect("ws://localhost:4000/socket")
    {:ok, _reply} = Stampede.Channels.join(socket, "room:lobby")

    for _ <- 1..10 do
      {:ok, _reply} = Stampede.Channels.push(socket, "room:lobby", "new_msg", %{body: "hi from #{vu.id}"})
      Process.sleep(1_000)
    end
  end
end
```

Save it as `loadtest/lobby.exs`, and run it with the dashboard on
http://127.0.0.1:4040:

```console
$ mix stampede.run loadtest/lobby.exs --dashboard
```

That ramps up to 500 VUs over 30 seconds, holds them for a minute and ramps
down. At the end you get a summary. This one is 6,000 VUs across three nodes,
all on my laptop along with the Phoenix app:

```
Demo.Chat ran for 15.0s

  metric          count   rate/s     mean     p50      p90      p95      p99       max
  channel.join     6000   399.89  10.72ms  5.49ms  18.59ms  31.90ms  97.77ms  103.81ms
  channel.push   139348  9287.39   2.56ms   854µs   6.84ms  11.27ms  22.25ms   55.84ms
  ws.connect       6000   399.89  16.28ms 11.50ms  28.29ms  35.25ms 134.64ms  209.06ms

  thresholds
    pass  channel.join p95 <= 500.00ms (31.90ms)
    pass  iteration.errors count <= 0 (0)
```

A failed threshold makes the task exit with status 1, so it works in CI as it
is.

## Find your limit

The real question is usually "how many users can it handle?", so Stampede
answers it directly:

```console
$ mix stampede.run loadtest/lobby.exs --find-limit
```

It adds users a step at a time and checks your thresholds over each step. The
first step that breaks one ends the run, and you get the most users that held,
and why the next step didn't. Each step ramps for 5 seconds and holds for 30 by
default, and `--start`, `--step`, `--up-to` and `--hold` change that. Here's
the report of a run that climbed to 600,000 users, with every step that held
shaded green:

![The HTML report of the 600,000-user run: held 600,000 VUs, each find-limit step shaded green, with the latency of joins, pushes and connects](https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/report-600k.png)

`--badge badge.svg` writes a badge with the result, for your README:

![load tested: 2,000,000 VUs](https://raw.githubusercontent.com/mandar1045/stampede/main/assets/badge-2m.svg)

## See inside your app

A load test tells you when your app got slow, not why. With `--probe`,
Stampede watches the app from the inside while the test runs, with no changes
to it. The app only needs a node name and a cookie:

```console
$ elixir --name app@127.0.0.1 --cookie secret -S mix phx.server
$ elixir --name loader@127.0.0.1 --cookie secret -S mix stampede.run loadtest/lobby.exs --probe app@127.0.0.1
```

You get the server's schedulers, memory, processes, run queue and longest
message queues every second. Phoenix requests, channel events, LiveView events
and Ecto queries come back as `server.*` metrics you can set thresholds on.
This is what the probe saw on the way to 600,000 users, with 1.2 million
processes on 4 cores:

![The Server section of the HTML report: schedulers, memory, 1.2 million processes and the run queue on the way to 600,000 users](https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/report-server-600k.png)

It watches your database too: how long queries waited for a connection from
the Ecto pool, and for Postgres, its own commits, writes, reads and what its
sessions were waiting on, over one connection of its own outside your pool.
When a `--find-limit` step fails, the verdict puts it together. Here it is on
my laptop, with Postgres held to a fifth of a CPU so it would be the limit:

```
  limit
    Held 250 VUs. At 350 VUs, iteration.errors count was 64, over 0. Queries waited up to
    171.94ms for one of the database pool's 2 connections. Postgres was mostly busy running
    queries. The app's schedulers were only 16% busy, so the database was the limit, not the app.
```

It also tells you where the time went. Every second, it says what the
schedulers spent their time on, and which kinds of process did the work. With
`--profile`, and at the end of every `--find-limit` step, it samples the
busiest processes' stacks for a few seconds, and names the functions their
work went to, and which line of your code called them. Every Ecto query is
timed by its SQL, with how many times it ran per request, and Postgres's own
time for it when `pg_stat_statements` is there. On a fresh Phoenix app with an
N+1 query in its feed:

```
    Held 140 VUs. At 160 VUs, http.request p95 was 110.23ms, over 100.00ms. [...] The query
    SELECT c0."id", c0."body", c0."post_id", c0."inserted_at", c0."updated_at" FROM "comments"
    AS c0 WHERE (c0."post_id" = $..., from anonymous fn/1 in PostappWeb.FeedController.index/2
    (lib/postapp_web/controllers/feed_controller.ex:16), ran 20 times per request, which is
    often an N+1: a query for each row, where one query for all of them would do. It went from
    871µs to 5.94ms at p95
```

![The HTML report of the N+1 feed: the functions the busiest processes were in, each with the line of the app's code that called it, and a flame graph with the app, its dependencies, and Erlang and Elixir in their own colors](https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/report-profile-feed.png)

With the comments loaded in one query, it held 220 VUs. The app and both runs
are in
[`bench/inside`](https://github.com/mandar1045/stampede/tree/main/bench/inside).

The agent costs a little: on that app, 1.2% of its CPU at the same load, and
5% more while profiling. Its code is removed when the test ends. The
[guide](https://stampede.hexdocs.pm/probe.html) covers real deployments.

## Check every message arrived

Fast isn't enough for a chat: every message has to reach everyone. Add
`track: true` to a push or cast, and every VU that gets it checks that each
sender's messages arrive once and in order, with nothing to change on the VUs
that receive them:

```elixir
:ok = Stampede.Channels.cast(socket, room, "shout", %{body: "hello"}, track: true)
```

LiveView events (`Stampede.LiveView.click/4` with `track: true`, checked
when the LiveView passes them on with `push_event/3`) and raw WebSocket JSON
(`Stampede.WebSocket.send/3`) work the same way.

Here are 2,000 users in 20 rooms of a fresh Phoenix app on my laptop. I killed
the app with `kill -9` a minute in and started it again 5 seconds later:

```
  delivery
    5,188,582 tracked messages received: 0 lost, 7,787 missed while disconnected, rejoined in 10.33s at p95, 0 duplicates, 0 out of order
```

Everyone who stayed connected got every message. All 1,993 users who were
cut off came back, in 10.33 seconds at p95, and the 7,787 messages sent while
they were away are counted, so you see what a restart costs your users.
`{"delivery.lost", count: 0}` as a threshold fails the run if one goes
missing. The [guide](https://stampede.hexdocs.pm/delivery.html) has the
whole scenario.

## Break things on purpose

With `--chaos`, Stampede breaks parts of your app while it's under load, and
says what users saw: kill a process, a channel or a node, suspend a process,
or split two of your nodes for a while. Here's a chat on two clustered nodes,
with every message tracked:

```elixir
chaos: [
  [at: [second: 20], split: {:"app@127.0.0.1", :"app2@127.0.0.1"}, for: [second: 15]],
  [at: [second: 50], kill: Postapp.PubSub.PIDPartition0, on: :"app@127.0.0.1"],
  [at: [second: 80], kill_node: :"app2@127.0.0.1"]
]
```

```
  chaos
      20.3s  split app@127.0.0.1 from app2@127.0.0.1 for 15s: [...]
             29,880 lost, 0 missed while away, no errors, [...] back to before in 16.2s
      50.7s  kill Postapp.PubSub.PIDPartition0 on app@127.0.0.1: [...]
             rejoined in 694.12ms at p95 (max 708.14ms), 755 lost, 1,094 missed while away, 51 errors [...]
      80.1s  kill node app2@127.0.0.1: halted app2@127.0.0.1
             100 connections dropped, rejoined in 421.00ms at p95 (max 421.00ms), 0 lost, 1,357 missed while away, [...]
```

The split looked fine by every other measure: no errors, every connection up,
and fast replies. But 29,880 messages never got across. Chaos only runs when
you pass `--chaos`, and a node is only taken down when you name it. The
[guide](https://stampede.hexdocs.pm/chaos.html) has every action and what it
does to your app.

The HTML report has the same in a table, and marks each action on every chart.
This is a cluster of two Supabase Realtime nodes:

![The HTML report of chaos on a two-node Supabase Realtime cluster: a 15-second split lost 40,130 tracked messages with no errors, then what killing 40 channels and a registry partition did to users](https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/report-chaos-realtime.png)

## Record a session

Writing a LiveView scenario by hand means looking up event names and form
fields. Instead, click through your app once and let Stampede write it:

```console
$ mix stampede.record SignIn
```

It starts your app. Use it in the browser as a user would, then press Enter.
Here it's recording a sign-in on a `phx.gen.auth` app:

![Signing in to a phx.gen.auth app in Firefox while Stampede records it](https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/sign-in.gif)

The scenario it writes has your clicks, forms, uploads, channels, navigation
and pauses. Signing in goes through the real form, with a fresh CSRF token and
session for each VU, and passwords and tokens become `"CHANGE_ME"` so they
don't end up in a file you might commit. The
[guide](https://stampede.hexdocs.pm/recording.html) shows a full recorded
scenario.

## Load test with a crowd like yours

Real users don't all take the path a scenario does. `mix stampede.crowd`
watches your app's users for a while and builds a model of them: where they
start, which step follows which and how often, how long they pause, and how
many arrive each minute. It keeps the names of routes, events and topics,
never the values in them, or anything that says who a user is:

```console
$ elixir --name loader@127.0.0.1 --cookie secret -S mix stampede.crowd --probe app@127.0.0.1 --for 1h
$ mix stampede.gen.crowd loadtest/crowd.json --scale 10
```

The second writes a scenario that walks the model, ten times the crowd, with
`CHANGE_ME` where a step needs a value the recording didn't keep. The
[guide](https://stampede.hexdocs.pm/crowd.html) has the rest.

## Watch it anywhere

**The dashboard.** `--dashboard` serves the page in the animation at the top
on http://127.0.0.1:4040. It updates every second, and shows the full results
when the run is over.

**Your app's LiveDashboard.** Add Stampede's page to the route:

```elixir
live_dashboard "/dashboard",
  additional_pages: [stampede: Stampede.LiveDashboard]
```

Any run with `--probe` then shows up live in a Stampede tab, next to the
dashboard's processes and ports, and stays there after the load test has gone:

![LiveDashboard's Stampede tab following the 600,000-user run, replayed from its saved results, through to 600,000 users with 0 errors](https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/livedashboard-tab-600k.gif)

**Livebook.** [![Run in Livebook](https://livebook.dev/badge/v1/blue.svg)](https://livebook.dev/run?url=https%3A%2F%2Fgithub.com%2Fmandar1045%2Fstampede%2Fblob%2Fmain%2Fnotebooks%2Fload_test.livemd)
Add Stampede and Kino, and pick **Load test** from the **+ Smart** menu. You
fill in what to test, a page, a LiveView, a channel or an AI chat API, and how
many users, and it writes and runs the scenario:

```elixir
Mix.install([{:stampede, "~> 1.5"}, {:kino, "~> 0.14"}])
```

![The Load test smart cell in Livebook: what to load test, how many users, and the app's node to probe](https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/livebook-smart-cell-form.png)

Any `Stampede.Result` shows as the report in a notebook, so a saved run looks
like this:

![The 600,000-user run's saved results shown as the report in Livebook](https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/livebook-report-600k.png)

**A file.** `--html report.html` writes the same charts into one file with
nothing else to load, for CI to keep. `--out results.json` saves everything,
and `mix stampede.report results.json` turns a saved run back into the report.

## What it has held

The first four ran on AWS with stock settings, and every user behaved like a
real client: joining, sending heartbeats every 30 seconds and a message every
30 to 60. The commands, logs and reports are in
[`bench/million`](https://github.com/mandar1045/stampede/tree/main/bench/million).

### 2,000,000 users on stock Phoenix

One 16-core, 128 GB server, with Stampede on eight smaller machines, stepping
up 250,000 users at a time. A step only passed with joins and messages under 1
second at p95 and no errors:

| Users | Server CPU | Server memory |
|---:|---:|---:|
| 1,000,000 | 37–48% | 52 GB |
| 1,500,000 | 54–60% | 77 GB |
| **2,000,000** | **78–84%** | **103 GB** |

Memory came to about 51 KB a user, so the CPU set the limit: two million users
send well over 100,000 heartbeats and messages a second. This is the dashboard
at the end of the 2,000,000 step:

![The dashboard at 2,000,000 users, with the server's own CPU, memory and processes](https://raw.githubusercontent.com/mandar1045/stampede/main/assets/benchmark-2m.png)

The best-known Phoenix number is the core team's 2 million connections from
2015, on a 40-core machine, where each connection joined and then sat idle.
This was 16 cores, with every user active.

### 600,000 users on 4 cores

Stock Phoenix on one 4-core, 32 GB server held 600,000 users with no errors.
At the 600,000 step, joins took 31ms and messages 10ms at p95, at 76% CPU. Its
memory was 98% full by then, about 47 KB a connection, so that's as far as
this server goes. Here's that run replayed from its saved results in the
dashboard, with its report [above](#find-your-limit):

![The dashboard following the 600,000-user run, replayed from its saved results and sped up, through every find-limit step to 600,000 users with 0 errors](https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/dashboard-600k.gif)

### 50,000 users on a real product

An open source real-time server built with Phoenix, self-hosted from its
official release on the same 4 cores. With 100 users in each channel and every
message going to all of them, it held 50,000 users for 10 minutes, delivered
80.9 million messages, and round trips stayed at 5.71ms at p95.

I checked it against things that don't come from Stampede. The server's own
metrics in Grafana counted 50,001 users, the 50,000 plus one real browser:

![The server's own metrics in Grafana, climbing to 50,000 connected users and about 112,000 events a second, then holding](https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/grafana-50k.gif)

And a real client in Firefox, in the same channel as the load test, received
its messages:

![A real browser client, subscribed and receiving the load test's messages during the run](https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/real-browser.gif)

99.996% of the messages that should've arrived did, and the server logged no
errors until the users disconnected at the end. There are videos of
[the dashboard](https://github.com/mandar1045/stampede/blob/main/bench/million/results/20261031-realtime-hold-50k/videos/stampede-dashboard.mp4),
[LiveDashboard inside the server](https://github.com/mandar1045/stampede/blob/main/bench/million/results/20261031-realtime-hold-50k/videos/livedashboard.mp4)
and the rest in the repo, and the
[case study](https://stampede.hexdocs.pm/supabase_realtime.html) has what this
one workload doesn't show.

I also ran it as a cluster of two nodes, with users in each room on both:
1,077,111 tracked broadcasts crossed it with none lost, and while the two
nodes were split for 15 seconds, every message between them was lost without
an error or a dropped connection. That run is in
[`bench/realtime`](https://github.com/mandar1045/stampede/tree/main/bench/realtime).

### 40,000 users with a real database

The runs above barely touch a database, so this is a chat app that keeps every
message in Postgres: a fresh `mix phx.new` app with Ecto's default pool of 10,
and Postgres 17 on its default settings on a machine of its own, seeded with 1
million users, 10,000 rooms and 100 million messages. Each user joins a room,
which reads its latest 50 messages, then sends a message, written before the
reply comes back, or scrolls up for older ones.

![The dashboard climbing to 40,000 users with 0 errors on the chat app, replayed from the run's saved results](https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/dashboard-postgres-40k.gif)

| Users | Join p95 | Send p95 | Scroll up p95 | Errors |
|---:|---:|---:|---:|---:|
| 20,000 | 4.58ms | 3.20ms | 38.96ms | 0 |
| **40,000** | **6.31ms** | **178.14ms** | **167.77ms** | **0** |

Much smaller than 2,000,000, as it should be: every user reads and writes a
real database. Past 40,000 it hit three limits at once: the app's schedulers
were 96% busy, queries waited for one of the pool's 10 connections, and
Postgres was mostly waiting to write its log to disk. Working that out by hand
is what made me teach `--probe` to watch the database.

### 100,000 users, every message checked

Also on AWS: one 8-core server running a stock Phoenix app, with 100,000
users in rooms of 100, each saying something every 60 to 120 seconds, which
the app sends to everyone in the room. That's about 87,000 deliveries a
second. Stampede checked every one of them arrived, once and in order, with
the probe and the profiler watching the server:

| | 100,000 users, 15 minutes | 50,000 users, an hour |
|---|---:|---:|
| Messages delivered | 78,550,968 | 205,921,200 |
| Lost, duplicated, out of order | 0, 0, 0 | 0, 0, 0 |
| Delivery p50 / p99 | 646µs / 1.50ms | 620µs / 1.20ms |

![The HTML report of 100,000 users on AWS with every message checked: 78,550,968 messages, 0 lost, 0 missed, delivery p95 1.15ms](https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/report-delivery-100k.png)

Checking every delivery cost the load test about 2 points of CPU and 20 KB a
user, and the server nothing, and over the hour the server's memory held.
The runs are in
[`bench/million`](https://github.com/mandar1045/stampede/tree/main/bench/million#what-checking-every-message-costs-at-100000-users-december-7-2026).

### 12,000 LiveView users on my laptop

A fresh Phoenix app in production mode, with a LiveView page where every user
loads the page, joins, clicks and stays for about 20 seconds, with the app and
the load test sharing my laptop:

| Users | Join p95 | Click p95 |
|---:|---:|---:|
| 1,000 | 2.67ms | 1.41ms |
| 4,000 | 3.46ms | 1.83ms |
| 8,000 | 6.57ms | 5.60ms |
| 12,000 | 11.97ms | 11.05ms |

No errors, and Stampede never found where it breaks.

## What it speaks

**Phoenix Channels.** `Stampede.Channels` does what the JavaScript client
does: `connect/2` with either serializer, `join/4`, `push/5` and `leave/3`
that wait for the reply, `cast/4`, `await/4` for broadcasts, heartbeats and
binary payloads. It records `ws.connect`, `channel.join`, `channel.push`,
`channel.leave` and `channel.messages`. There are guides for
[Presence](https://stampede.hexdocs.pm/presence.html) and
[Absinthe subscriptions](https://stampede.hexdocs.pm/absinthe.html).

**LiveView.** `Stampede.LiveView` loads the page and joins the LiveView on it
with its CSRF token and cookies, like a browser:

```elixir
{:ok, view} = Stampede.LiveView.connect("http://localhost:4000/posts/new")
{:ok, _reply} = Stampede.LiveView.change(view, "validate", %{"post" => %{"title" => "Hi"}})
{:ok, _reply} = Stampede.LiveView.submit(view, "save", %{"post" => %{"title" => "Hi there"}})
{:ok, _view} = Stampede.LiveView.navigate(view, "/posts")
```

`click/4`, `patch/3`, `upload/4` and `await/2` cover the rest, and pages
behind a login work through redirects or the real form, as the
[login guide](https://stampede.hexdocs.pm/login.html) shows.

**HTTP.** `Stampede.HTTP.get/2` and `post/2` keep each VU's connections open
like a browser, and keep cookies with `cookies: true`. They record
`http.request`.

**Plain WebSockets.** `Stampede.WebSocket` is for servers that don't use
Channels, such as a `WebSock` handler or a GraphQL endpoint.

**AI chat APIs.** `Stampede.LLM` load tests anything with an OpenAI-style chat
API, such as Ollama, vLLM or llama.cpp. It records time to first token, the
gaps between tokens and tokens per second. On 8 CPU cores, Ollama held 6
people chatting at once with a small model, and 12 with
`OLLAMA_NUM_PARALLEL=4`. The [guide](https://stampede.hexdocs.pm/llm.html) has
a one-file script.

## Writing scenarios

**Load.** `stages` moves the number of VUs in straight lines, and
`vus: 100, duration: [minute: 1]` holds them. VUs wait for their last iteration
before the next, so a slow server quietly gets less load. `rate` keeps starting
iterations on schedule however long they take:

```elixir
[rate: 200, duration: [minute: 5], max_vus: 1_000]
```

`--vus`, `--rate` and `--duration` override them on the command line, and
`--parallel` runs several scenarios at once, such as readers and writers.

**Checks and thresholds.** Checks are assertions that don't stop the
iteration. Thresholds are what a run has to stay within to pass:

```elixir
Stampede.check("status is 200", response.status == 200)

thresholds: [
  {"channel.join", p95: 250, max: 2_000},
  {"status is 200", failed_rate: 0.01},
  {"iteration.errors", count: 0}
]
```

Timings have `min`, `mean`, `p50`, `p90`, `p95`, `p99` and `max` in
milliseconds, accurate to 1% however many samples there are. Add your own with
`Stampede.measure/2`, `Stampede.increment/2` and `Stampede.record/3`.

**Errors.** When an iteration raises, it's counted under `iteration.errors`
and listed in the summary, and the VU starts its next one. Sockets opened in an
iteration are closed when it ends.

## In CI and beyond

**Your test suite.** `Stampede.ExUnit` fails a test when a threshold fails:

```elixir
test "the lobby holds 200 users" do
  assert_load(MyApp.Load.Lobby, vus: 200, duration: [second: 30])
end
```

**Every pull request.** Stampede's GitHub Action load tests a pull request
and the branch it goes into, in the same job, comments with what got slower,
and fails the job when a timing got more than 20% slower in every one of
three runs. `mix stampede.gen.ci loadtest/home.exs` writes the workflow. The
[guide](https://stampede.hexdocs.pm/ci.html) has the rest, and
[a demo repo](https://github.com/mandar1045/stampede-ci-demo/pulls) has two
pull requests on a fresh Phoenix app: one that changes nothing and passes,
and one that makes the home page 20ms slower and fails:

![Stampede's GitHub Action commenting on a pull request that made the home page 20ms slower: http.request p95 from 10.00ms to 29.45ms, marked FAIL](https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/ci-comment-demo.png)

**More machines.** One machine runs out of CPU or ports long before a good
Phoenix server does. Start a node on each extra machine and pass
`--nodes worker@host`. VUs are split evenly and the metrics merged. The
[guide](https://stampede.hexdocs.pm/distributed.html) covers networks.

**A plain script.** `Mix.install([{:stampede, "~> 1.5"}])` and
`Stampede.run(Lobby, vus: 100, duration: [minute: 1])` work without a Mix
project.

**Your own metrics.** There are `:telemetry` events for every timing, counter
and check, and for each second of a run.

## Every version, in pictures

What each release showed, newest first: the pictures above, and those that
earlier versions of this README had.

### v1.5.0 (December 8, 2026)

Checking that every message arrived, chaos under load, the profiler, recording a crowd, and the CI gate.

<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/report-delivery-100k.png" width="49%%" alt="The HTML report of 100,000 users on AWS with every message checked: 78,550,968 messages, 0 lost, delivery p95 1.15ms">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/report-chaos-realtime.png" width="49%%" alt="The HTML report of chaos on a two-node Supabase Realtime cluster: a 15-second split lost 40,130 tracked messages with no errors">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/report-profile-feed.png" width="49%%" alt="The HTML report of the N+1 feed: the functions the busiest processes were in, each with the line of the app's code that called it, and a flame graph">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/ci-comment-demo.png" width="49%%" alt="Stampede's GitHub Action commenting on a pull request that made the home page 20ms slower, marked FAIL">

### v1.4.0 (November 8, 2026)

A real database, 40,000 users with Postgres, a Stampede page in LiveDashboard, load tests in Livebook, and a new look for the dashboard and the report.

<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/dashboard-postgres-40k.gif" width="49%%" alt="The dashboard climbing to 40,000 users with 0 errors on the chat app, replayed from the run's saved results">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/postgres-chat-40k.gif" width="49%%" alt="The dashboard before its new look, on the 40,000-user chat app: VUs, the server's schedulers, memory, processes and run queue, and the latency of joins, history and sends">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/report-600k.png" width="49%%" alt="The HTML report of the 600,000-user run: held 600,000 VUs, each find-limit step shaded green, with the latency of joins, pushes and connects">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/report-server-600k.png" width="49%%" alt="The Server section of the HTML report: schedulers, memory, 1.2 million processes and the run queue on the way to 600,000 users">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/dashboard-600k.gif" width="49%%" alt="The dashboard following the 600,000-user run, replayed from its saved results and sped up, through every find-limit step to 600,000 users with 0 errors">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/livedashboard-tab-600k.gif" width="49%%" alt="LiveDashboard's Stampede tab following the 600,000-user run, replayed from its saved results, through to 600,000 users with 0 errors">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/livedashboard-tab.gif" width="49%%" alt="A probed run in LiveDashboard's Stampede tab, sped up, ramping to 200 users with 0 errors next to the run before it">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/livebook-smart-cell.gif" width="49%%" alt="The Load test smart cell in Livebook, sped up: the run shows live, then the report with the app's own numbers">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/livebook-smart-cell-form.png" width="49%%" alt="The Load test smart cell in Livebook: what to load test, how many users, and the app's node to probe">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/livebook-report-600k.png" width="49%%" alt="The 600,000-user run's saved results shown as the report in Livebook">

### v1.3.2 (November 4, 2026)

2,000,000 users on one 16-core Phoenix server.

<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/dashboard-2m.gif" width="49%%" alt="The dashboard following a real run, sped up, as one Phoenix server climbs to 2,000,000 users with 0 errors">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/benchmark-2m.png" width="49%%" alt="The dashboard at 2,000,000 users, with the server's own CPU, memory and processes">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/badge-2m.svg" alt="load tested: 2,000,000 VUs">

### v1.3.1 (November 1, 2026)

The 50,000-user run on a real product, from the load test, the server's own metrics and a real browser, and signing in recorded.

<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/dashboard-50k.gif" width="49%%" alt="The dashboard following a real run, sped up, as it ramps up to 50,000 users and holds them for 10 minutes">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/grafana-50k.gif" width="49%%" alt="The server's own metrics in Grafana, climbing to 50,000 connected users and about 112,000 events a second, then holding">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/real-browser.gif" width="49%%" alt="A real browser client, subscribed and receiving the load test's messages during the run">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/livedashboard-ramp.gif" width="49%%" alt="Phoenix LiveDashboard inside the server, climbing to 50,020 ports and about 100,000 processes on a 4-core Arm machine">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/readme/sign-in.gif" width="49%%" alt="Signing in to a phx.gen.auth app in Firefox while Stampede records it">

### v1.3.0 (November 1, 2026)

Recording a session, seeing inside your app with the probe, AI chat APIs, 600,000 users on 4 cores, and 50,000 on a real product.

<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/benchmark-600k.png" width="49%%" alt="The HTML report of the 600,000-user run">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/benchmark-server.png" width="49%%" alt="The Server section of the HTML report">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/realtime-50k.png" width="49%%" alt="The server's own metrics during the run, holding 50,000 connected users at about 112,000 events a second">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/realtime-50k-livedashboard.png" width="49%%" alt="Phoenix LiveDashboard in Realtime during the run, with 50,020 ports and 100,749 processes on a 4-core Arm machine">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/grafana.png" width="49%%" alt="Grafana showing a run ramping up to 200 users, with its requests per second and latency">
<img src="https://raw.githubusercontent.com/mandar1045/stampede/main/assets/badge-600k.svg" alt="load tested: 600,000 VUs">

### v1.2.0 (October 29, 2026)

`--find-limit`, which finds how many users your app can take, and the badge it writes.

<img src="https://raw.githubusercontent.com/mandar1045/stampede/v1.2.0/assets/badge-example.svg" alt="load tested: 12,000+ VUs">

### v1.1.0 (October 24, 2026)

The live dashboard.

<img src="https://raw.githubusercontent.com/mandar1045/stampede/v1.1.0/assets/dashboard.gif" width="70%" alt="The dashboard following a run as it ramps up to 400 users and back down">

### v1.0.0 (October 20, 2026)

The first release, with no pictures: it printed the summary at the end of a run, as Stampede still does.

## Guides

  * [Pages behind a login](https://stampede.hexdocs.pm/login.html)
  * [Phoenix Presence](https://stampede.hexdocs.pm/presence.html)
  * [Checking every message arrived](https://stampede.hexdocs.pm/delivery.html)
  * [Breaking things on purpose](https://stampede.hexdocs.pm/chaos.html)
  * [GraphQL subscriptions with Absinthe](https://stampede.hexdocs.pm/absinthe.html)
  * [Load tests in CI](https://stampede.hexdocs.pm/ci.html)
  * [Spreading the load over machines](https://stampede.hexdocs.pm/distributed.html)
  * [Load testing AI chat APIs](https://stampede.hexdocs.pm/llm.html)
  * [Seeing inside your app](https://stampede.hexdocs.pm/probe.html)
  * [Watching a run in Prometheus and Grafana](https://stampede.hexdocs.pm/prometheus.html)
  * [Recording a session](https://stampede.hexdocs.pm/recording.html)
  * [Recording a crowd](https://stampede.hexdocs.pm/crowd.html)
  * [Case study: Supabase Realtime](https://stampede.hexdocs.pm/supabase_realtime.html)

## Why not k6, Locust or Artillery?

They're good tools, especially for plain HTTP APIs. For Phoenix, though, they
see a channel as just another WebSocket, so you end up writing the protocol
yourself: joins, refs, replies and heartbeats. LiveView is harder still, since
the socket needs tokens from a page load before it can connect. Stampede
handles all of that, and because scenarios are Elixir, you can reuse your own
modules and test data in them.

## Status and roadmap

Stampede is young. Its test suite runs real load tests against a Phoenix app
on every change, but expect rough edges, and please tell me when you hit one.
What I'm working on next:

  * LiveView at the same scale as Channels
  * A command line tool that doesn't need Elixir installed
  * More protocols: Socket.IO and GraphQL over WebSocket

Ideas and questions go in
[Discussions](https://github.com/mandar1045/stampede/discussions), bugs in the
issues, and [CONTRIBUTING.md](https://github.com/mandar1045/stampede/blob/main/CONTRIBUTING.md)
explains how to work on Stampede itself.

## License

Copyright 2026 Mandar Joshi

Licensed under the Apache License, Version 2.0, found in the LICENSE file.
