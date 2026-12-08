# Changelog

## v1.5.1 (2026-12-08)

  * `mix igniter.install stampede` works with Igniter 0.9, which wrote the
    dependency as `{:stampede, "~> 1.0", only: :dev, :test}`, which doesn't
    compile, so the install stopped there. Stampede now writes it itself, as
    `only: [:dev, :test]`

## v1.5.0 (2026-12-08)

A load test that only counts errors can pass while users lose messages, so
this release looks past the errors. It checks that every message reached
everyone in the room, shows where your app spends its time and which
queries it runs, breaks the app on purpose under load to see what users go
through, records how your real users move through the app to replay them,
and runs in CI to catch a pull request that made things slower. I tried it
all on Supabase Realtime, a real two-node cluster, which found five bugs in
Stampede before you could, and at 100,000 users on AWS.

  * A CI gate. Stampede's GitHub Action (`uses: mandar1045/stampede@v1.5.0`)
    load tests a pull request and the branch it goes into, in the same job,
    comments with what changed, as one comment each push updates, and fails
    when something got slower. `mix stampede.gen.ci` writes the workflow, as
    does `mix igniter.install stampede --ci`
  * `--repeat N` and `repeat:` run a scenario N times after a warm-up, and
    report the median of each number, with each timing's range as `:spread`
  * `--baseline file` and `baseline:` check a run against an earlier one:
    every timing's p95 may get `--max-regression` percent slower, 20 by
    default, and thresholds can be relative to it, such as
    `{"channel.join", p95: "+10%"}`. A timing only fails when every repeated
    run was over its limit, and is marked "maybe" when only some were.
    `mix stampede.compare` does the same with repeated runs
  * Recording a crowd. `mix stampede.crowd` watches an app's real users
    through distribution, for a while, and builds a model of them: where
    they start, which step follows which and how often, the pauses before
    each, session lengths and arrivals per minute. Steps are kept by name,
    such as `GET /posts/:id` or a LiveView event, never with values, and
    sessions by a salted hash that never leaves the app. `mix
    stampede.gen.crowd` writes a scenario that walks the model with
    `Stampede.Crowd.walk/3`, at the recorded rate times `--scale`. See the
    "Recording a crowd" guide
  * Chaos. A run with `chaos:` actions, and `--chaos` or `chaos: true`,
    breaks the app on purpose while it's under load: kills a registered
    process, some processes of a kind, or a node, suspends a process, splits
    two of the app's nodes for a while, or runs a shell command. For each, it
    says what the users saw until the next one: connections dropped, errors
    by kind, rejoin times, messages lost and missed, and how long until the
    app was back to how it was. Actions are marked on every chart. A
    scenario's actions are never taken without `--chaos`. See the "Breaking
    things on purpose" guide
  * The probe connects to the app's nodes as a hidden node, so the load test
    isn't part of the app's cluster
  * The probe works on a node where telemetry is loaded but not started
  * Where the time went, inside your app. With `--probe`, every second, the
    share of the app's scheduler time spent running code, garbage collecting,
    in ports and spinning, and every 5 seconds, which kinds of process did
    the work, by reductions, such as `MyAppWeb.RoomChannel.join/3`. In the
    summary, the dashboard, the HTML report and the JSON
  * Profiles. `profile: true` or `--profile` samples the busiest processes'
    stacks for 5 seconds halfway through a run, or at the times given with
    `profile: [at: ...]` or `--profile-at`. A `--find-limit` run with a probe
    profiles the end of every step, and judges the step without those
    seconds. The summary names the functions the work went to, and for
    Erlang's, Elixir's and dependencies' functions, which of the app's own
    called them, and on which line. The HTML report adds a flame graph, and,
    for `--find-limit`, each function's share at every step
  * Queries by their SQL. Every Ecto query is timed by its SQL, without its
    parameters, with how many times it ran per request, which of the app's
    functions ran it, and with `pg_stat_statements`, Postgres's own mean time
    and rows per call. For `--find-limit`, also step by step
  * A `--find-limit` verdict names what stood out at the step that failed:
    one process doing most of the work, the function the busiest processes
    were in, a query that ran five times or more per request, the query that
    slowed down the most, and the longest message queue
  * `mix stampede.compare` shows how the busiest functions' shares and the
    queries' p95 changed between two runs that probed the app
  * The probe works against an app that has another version of Stampede as a
    dependency, loading its own code for the run and putting the app's back
  * Faster metrics under load. Each count is kept per scheduler, as thousands
    of processes adding to the same one at once waited on each other, which
    took about 5µs an update on 12 cores, and now takes about 50ns. This was
    much of the CPU that tracking messages cost
  * Checking every message arrived. A `Stampede.Channels.push/5` or
    `cast/5` with `track: true` carries a marker, and every VU that gets it
    checks that each sender's messages reach it once and in order. Runs
    count `delivery.received`, `delivery.lost`, `delivery.missed` (sent while
    a VU's connection was down), `delivery.duplicates` and
    `delivery.reordered`, and time `delivery.latency`. The summary says how
    many were lost and missed even when it's none. See the "Checking every
    message arrived" guide
  * `channel.rejoin`: when a VU's connection drops, the time until it joins
    the same topic again
  * The same check for LiveView and raw WebSockets. `Stampede.LiveView`'s
    `click/4`, `change/4` and `submit/4` take `track:`, and events the
    LiveView passes on with `push_event/3` are checked. `Stampede.WebSocket`
    sends maps as JSON, `send/3` takes `track:`, and a marker anywhere in a
    text frame is found. Both take a stream name, such as `track: "room:1"`,
    for VUs that send to more than one room. `ws.reconnect` times a raw
    WebSocket VU's way back after a drop
  * Tracking messages takes less memory. A socket that tracks messages
    makes a new copy of what it heard with each one, and the old copies
    piled up in its heap: 79 KB a socket that hears 100 senders, against 22
    KB for one that tracks nothing. Such sockets now collect all of their
    garbage each time, and hold 29 KB. With 2,000 VUs hearing 35,000
    messages a second, the load test held 158 MB less, for the same CPU.
    Sockets that track nothing are as before. The runs are in
    `bench/delivery`
  * `Stampede.LiveView.connect/2` and `Stampede.WebSocket.connect/2` take
    `:keep`, like `Stampede.Channels.connect/2`, so a VU that hears far more
    than it reads only holds on to what it waits for
  * `Stampede.Channels.cast/5` takes options
  * Compiling Stampede in an app without Kino no longer warns about the
    Livebook smart cell on Elixir 1.20
  * `--probe` reads Postgres's main settings when the run starts, such as
    `shared_buffers`, `random_page_cost` and `max_connections`, and says
    which are still Postgres's defaults. They're in the summary, the HTML
    report and the JSON, so runs before and after tuning say what changed
  * When the pool or Postgres was the limit, a `--find-limit` verdict says
    what to change: that the pool can grow, up to the connections Postgres
    allows, and which settings are still sized for a small machine
  * `--probe` sends how much WAL Postgres writes each second, charted in the
    dashboard and the HTML report
  * Replace cached HTTP connections observed closed before sending a new request,
    including POST and PATCH. Requests that were already attempted retain their
    existing retry rules.
  * On a node with more than 20,000 processes, where `--probe` looks at a
    sample of them, the work by kind of process can no longer add up to more
    than 100%
  * A profile that caught the busy processes running only a handful of
    times, or never, as happens with a process per connection, says it's
    too small to go by and how often they were caught waiting, instead of
    showing its shares, naming a hot function from them, or leaving the
    profile out without a word
  * A chaos action no longer counts as recovered from when the app never
    came back. Seconds without errors counted as recovered even when the
    users were only waiting to try again, so an app that was down for good
    could show "back to before in 5s". Now the main timing has to be done
    at least half as often as before, too
  * A chaos `kill` of a supervisor says so, as "killed the supervisor".
    Killing `MyApp.PubSub` took fresh Phoenix apps down within milliseconds,
    as its registry's partitions hold on to their names for a moment and
    every restart fails. The chaos guide says why, and what to kill instead
  * Recording a crowd follows a user through a login that starts a new
    session, as `phx.gen.auth` does, and through flash messages. Each cut a
    visitor in two: on a fresh `phx.gen.auth` app, half the sessions seemed
    to start at `POST /users/log-in`. The browser sends the cookie the last
    response set, so a request with a cookie it saw set carries on the same
    visitor, and sampling still takes all of a visitor or none
  * Scenarios from `mix stampede.gen.crowd` keep each visitor's cookies, so
    a login holds, start each visitor with none, count a LiveView event that
    goes to another page as handled, as saving a form often does, and show
    the call to fill in for requests other than GET
  * `Stampede.LiveView.change/4` says which field changed, as a browser
    does, which `handle_event/3` gets as `"_target"`
  * The probe works on an app that runs an older Elixir than the load test.
    Its code, compiled by Elixir 1.20, called a function 1.19 doesn't have,
    so the profiler crashed on Supabase Realtime, which runs 1.19. The runs
    on Realtime are in `bench/realtime`
  * `Stampede.Channels.await/4` returns `{:error, :channel_crashed}` or
    `{:error, :channel_closed}` as soon as the server says the channel
    crashed or closed, and from then until the topic is joined again,
    instead of waiting out its timeout. On Realtime, users that join again
    after a crash waited out their 10-second timeout first, and now join
    again in 2.55s at p95
  * Recording a crowd leaves out sessions that were already going when it
    started, and says how many: one whose first step is a channel push, a
    LiveView event or a patch can't have started there. Visitors walked from
    one had no channel or page for their steps, and did nothing. On
    Realtime, where people stay connected, a recording that began during a
    ramp left out 28 of 100
  * A profile looks for the busiest processes as it starts. It used to
    take them from the probe's last look, which can be 5 seconds old, so it
    missed processes started since, such as those of the `--find-limit`
    step it profiled, and could come back empty
  * `mix stampede.gen.crowd --out` into another directory writes a path to
    the model that works from there, and makes the directory. A scenario for
    channels alone no longer warns about `@base`
  * A run's timeline adds up to its totals. When the plan ended, the VUs
    were stopped after its last second was counted, so an iteration one
    finished before the stop reached it was in the totals and in no second:
    with 200 VUs, about 250 of 39,000. The last second is now counted once
    they've stopped
  * Messages that still come on a topic a VU left on purpose aren't
    counted as delivered. Phoenix replies to a leave before the channel
    stops, and the channel hears the topic until it has, so they did count,
    and became the start of what the VU's next join was owed. A LiveView's
    close after a leave no longer counts as a drop

## v1.4.0 (2026-11-08)

After the 2,000,000 run, the question I kept getting was: what about a real
database? So I load tested a chat app that keeps every message in Postgres,
with 100 million messages in it, and it held 40,000 users on one 16-core
server, with Postgres on a machine of its own. That test is why the probe now
watches your database, and why a `--find-limit` verdict tells you which part
gave out. Runs also show up where you already work now, in your app's
LiveDashboard and in Livebook.

  * `--probe` watches your database too. It sends how long queries waited for
    a connection from the Ecto pool every second, and for a Postgres repo it
    reads Postgres's own commits, writes, reads, connections and waits, over a
    connection of its own outside your pool. The dashboard and the HTML report
    chart them
  * A `--find-limit` verdict says why the step failed when the probe can tell:
    queries waiting on the pool, what Postgres was waiting on, such as writing
    its log to disk, and whether the app's own schedulers were the limit
  * A Stampede page for Phoenix LiveDashboard, `Stampede.LiveDashboard`. Add
    it to your app's dashboard, and a run that probes the app shows in a
    Stampede tab while it runs, next to the dashboard's own pages. Finished
    runs stay there, with the same results as the HTML report
  * Load tests in Livebook. With Kino in the notebook, a **Load test** smart
    cell writes and runs a scenario for a page, a LiveView, a channel or an AI
    chat API, and can probe your app's node. `Stampede.Kino.run/2` shows any
    run in the notebook while it goes, and any `Stampede.Result` shows as the
    report
  * A new look for the dashboard and the HTML report, and the LiveDashboard
    and Livebook views that share them. A `--find-limit` run leads with its
    verdict, the tiles fit the kind of test, so a run that holds connections
    shows its messages instead of "0 iterations", the steps are shaded on the
    users chart, thresholds are drawn on their latency charts, and the charts
    are grouped by load, latency, server and database
  * `mix stampede.report results.json` writes the HTML report of a saved run,
    and `Stampede.Reporter.from_json/1` reads results back from JSON
  * The bench has a new result: a chat app that keeps every message in
    Postgres, seeded with 100 million messages, held 40,000 users with no
    errors on one 16-core server, with Postgres on an 8-core machine of its
    own

## v1.3.2 (2026-11-04)

  * The README has the newest result: one 16-core Phoenix server held
    2,000,000 users with no errors

## v1.3.1 (2026-11-01)

  * The README's images and links now work on hex.pm, not just on GitHub
  * The README no longer says that signing in isn't recorded, because it is

## v1.3.0 (2026-11-01)

This one is about real apps. You can record yourself using your app and get a
scenario, signing in included, and see inside the app during a run without
changing it. Stampede can also load test AI chat APIs now, and it found new limits
for me: stock Phoenix held 600,000 Channels users on one 4-core server, and a real
open source Phoenix product held 50,000 users for 10 minutes on the same size of
machine. Everything needed to run those again is in `bench/million`.

  * `mix stampede.record` starts your app and records what you do in the
    browser, then writes it as a scenario, with your clicks, forms, uploads,
    channels, navigation and pauses, and signing in through a form. Passwords
    and other sensitive fields become `"CHANGE_ME"`, in forms, in JSON and in
    URLs. It's new, so it may still change
  * `Stampede.HTTP` keeps cookies with `cookies: true`, one set per VU and per
    host, and `Stampede.HTTP.clear_cookies/0` forgets them. `:cookies` on
    `Stampede.LiveView.connect/2` and `Stampede.SSE` shares them, so a scenario
    can sign in over HTTP and then open a LiveView as that user
  * `Stampede.HTTP`'s `:form` option sends a form as a browser would, and
    `Stampede.HTTP.csrf_token/1` reads the CSRF token out of a page
  * A guide to watching a run in Prometheus and Grafana
  * `Stampede.Channels.connect/2` takes a `:keep` function, for VUs in busy
    channels that hear far more than they read
  * `--probe app@host`, or `probe:` from code, watches the app from the inside
    during a run, with no changes to it: scheduler use, memory, processes, run
    queue and the longest message queues, charted in the dashboard and the
    HTML report, and Phoenix, LiveView and Ecto timings as `server.*` metrics.
    A `--find-limit` verdict says when the server's schedulers ran out, or
    when it went down
  * `Stampede.LLM` load tests AI chat APIs in OpenAI's format, such as Ollama,
    vLLM or llama.cpp. It records time to first token, the gaps between
    tokens, time per token and tokens per second, measured the same way as
    `vllm bench serve`. It's new, so it may still change
  * `Stampede.LLM.prompts_from_jsonl/2` reads conversations from benchmark
    datasets, and `Stampede.LLM.synthetic_prompt/1` makes prompts of a given
    length
  * `Stampede.SSE` reads Server-Sent Events from any server, with when each
    event arrived
  * `mix stampede.gen.scenario --llm` generates a scenario for a model server
  * The dashboard and the HTML report show tokens per second and time to
    first token for runs that chat with a model server

## v1.2.0 (2026-10-29)

This one answers the question I get asked most: how many users can my app
handle? It also comes out of a real test on AWS, where stock Phoenix on one
4-core server held 400,000 Channels users with no errors. That run found
the problems with Stampede itself fixed below, and everything needed to run
it again is in `bench/million`.

  * `--find-limit`, or `find_limit:` from code, answers "how many users can
    it handle?": the load goes up a step at a time until a threshold fails,
    and the result says the most users, or the highest rate, that passed.
    It's new, so its options and report may still change
  * `--badge`, and `Stampede.Reporter.to_badge/1`, write a README badge with
    the limit found
  * `mix stampede.gen.scenario --rate` generates a scenario that starts
    iterations at a rate
  * `mix stampede.compare --format markdown`, to post a comparison on a pull
    request
  * Finished runs on the dashboard can be downloaded as the HTML report or
    the JSON
  * Channels and WebSocket connections hibernate after 5 seconds without
    traffic. A VU holding a Channels connection went from about 37 KB of
    memory to 23 KB, which matters once you're holding hundreds of thousands
  * WebSocket connections use a 64 KB socket buffer instead of the few
    megabytes Mint sets. With 60,000 connections, that cut the load test's
    CPU by about a fifth
  * Runs measure how busy the load test itself is, every second. When it's
    90% busy or more, its own delays end up in its timings, so the summary
    and the HTML report say so, and a `--find-limit` verdict says the limit
    may be the load test's rather than the server's
  * A run ends on time and prints its summary even when its VUs keep the
    machine 100% busy. Its own processes run at high priority, and progress
    is printed without holding the run up
  * A VU whose iterations keep failing waits longer between tries: 100 ms,
    then 150, 200, 250, 500 ms, 1 s, 2 s and at most 5 s, much like Phoenix's
    JavaScript client before it reconnects. It was 100 ms every time, which
    piled more load onto a server, or a load test, that was already in
    trouble
  * Connections no longer go through Erlang's host lookup for every
    connect. IP addresses are used as they are, and host names are looked
    up once and kept for 5 minutes. Under heavy load, lookups queued behind
    each other and timed out as `nxdomain` errors that looked like the
    server failing
  * A run warns before it starts when a node may not allow enough processes
    or open files for its VUs, instead of failing halfway with errors that
    don't say why. It checks `ulimit -n` too, which the BEAM doesn't report

## v1.1.0 (2026-10-24)

This release is mostly about seeing what a load test is doing while it runs,
and about covering more of a Phoenix app.

  * A live dashboard: `mix stampede.run --dashboard`, or `Stampede.Dashboard`
    from code
  * `--parallel` and `Stampede.run_parallel/2` run several scenarios at once,
    each with its own options
  * LiveView uploads with `Stampede.LiveView.upload/4`, recorded as
    `"live.upload"`
  * `mix stampede.gen.scenario` generates HTTP, Channels, LiveView and
    WebSocket scenarios
  * `mix igniter.install stampede` adds Stampede and a first scenario to a
    project
  * `Stampede.ExUnit` runs load tests from a test suite
  * Binary payloads in `Stampede.Channels` with the `"2.0.0"` serializer, as
    `{:binary, data}`
  * Custom serializers through `Stampede.Channels.Serializer` and the
    `:serializer` option, for servers that extend the protocol
  * Elixir 1.18 is supported
  * New guides: pages behind a login, Phoenix Presence, Absinthe
    subscriptions, load tests in CI, spreading the load over machines, and a
    case study with real numbers

### Fixes

  * A payload that cannot be encoded raises in the caller of `push/5` or
    `cast/4`, instead of crashing the socket.

## v1.0.0 (2026-10-20)

First release.

  * Scenarios with setup data, stages and thresholds
  * Closed runs that keep a number of VUs busy, and open runs that start
    iterations at a rate with `:rate`, `:rate_stages` and `:max_vus`
  * `:graceful_stop`, to let VUs finish their iteration during a ramp down
    and at the end of the run
  * Timings with percentiles accurate to 1%, counters, and checks with
    `Stampede.check/2`
  * A Phoenix Channels client with heartbeats, replies, broadcasts and both
    serializers
  * A LiveView client that loads the page, following redirects, joins with
    its tokens and cookies, sends clicks, form changes and submits to the
    LiveView or one of its components, and patches and navigates between
    LiveViews
  * `Stampede.HTTP`, a client that keeps each VU's connections open between
    requests
  * `Stampede.WebSocket`, a client for plain WebSockets
  * Runs spread over several nodes with `:nodes`, loading the scenario on
    the nodes that miss it
  * A timeline of every second of the run, and telemetry events for runs,
    timings, counters and checks
  * Reports for the terminal, as JSON and as an HTML page with charts
  * `mix stampede.run`, which exits with status 1 when a threshold fails, and
    `mix stampede.compare`, to compare two runs and fail on regressions
