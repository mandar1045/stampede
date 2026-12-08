# Load tests in CI

A load test in CI answers one question: did this pull request make the app
slower? Stampede's GitHub Action runs your scenario on the pull request and on
the branch it goes into, in the same job, compares them, comments on the pull
request with what changed, and fails the job when something got slower.

## The workflow

`mix stampede.gen.ci` writes it:

```console
$ mix stampede.gen.ci loadtest/home.exs
```

Or, with Igniter, along with Stampede itself: `mix igniter.install stampede --ci`.
This is `.github/workflows/load.yml` for an app with Ecto and Postgres:

```yaml
name: Load test

on:
  pull_request:

jobs:
  load:
    runs-on: ubuntu-24.04

    # To comment on the pull request with what changed.
    permissions:
      contents: read
      pull-requests: write

    services:
      postgres:
        image: postgres:17
        env:
          POSTGRES_PASSWORD: postgres
        ports: ["5432:5432"]
        options: >-
          --health-cmd pg_isready --health-interval 5s
          --health-timeout 5s --health-retries 10

    steps:
      - uses: actions/checkout@v5
        with:
          # Both branches are load tested, one after the other.
          fetch-depth: 0

      - uses: erlef/setup-beam@v1
        with:
          elixir-version: "1.20"
          otp-version: "29"

      - uses: mandar1045/stampede@v1.5.1
        with:
          scenario: loadtest/home.exs
          setup: mix ecto.create && mix ecto.migrate
          start: mix phx.server
```

For each branch, the action checks it out, runs `setup`, starts the app with
`start` in the background, waits until `ready-url` answers, runs the scenario
with `--repeat`, and stops the app. The base branch's results become the
baseline of the pull request's. Its inputs:

| Input | What it is | Default |
|---|---|---|
| `scenario` | The scenario file | required |
| `start` | The command that starts the app | required |
| `ready-url` | A URL that answers once the app is up | `http://localhost:4000/` |
| `setup` | A command run on each branch before the app starts | none |
| `repeat` | How many times to run each branch after a warm-up | `3` |
| `max-regression` | How many percent slower a timing's p95 may get | `20` |
| `args` | Other options for `mix stampede.run`, such as `--duration 1m` | none |
| `comment` | Whether to comment on the pull request | `true` |

Both branches run in the same job, on the same machine, as CI machines vary
from one job to the next, and numbers from another job would mostly measure
that.

## What it comments

One comment, updated by every push. Here, a pull request that added a 20ms
sleep to every request:

```
## Load test

### Demo.Load.Home

| metric | stat | base | head | change |
|---|---|---:|---:|---:|
| home | p50 | 633µs | 23.40ms | **+3596.5% FAIL** |
| home | p95 | 955µs | 24.84ms | **+2502.1% FAIL** |
| home | p99 | 1.24ms | 25.35ms | **+1944.4% FAIL** |
| http.request | p50 | 633µs | 2.27ms | **+258.2% FAIL** |
| http.request | p95 | 936µs | 3.34ms | **+256.8% FAIL** |
| http.request | p99 | 1.23ms | 3.99ms | **+225.1% FAIL** |
| iteration | p50 | 633µs | 23.40ms | **+3596.5% FAIL** |
| iteration | p95 | 955µs | 24.84ms | **+2502.1% FAIL** |
| iteration | p99 | 1.24ms | 25.35ms | **+1944.4% FAIL** |

9 percentiles got more than 20.0% slower
```

The [demo repo](https://github.com/mandar1045/stampede-ci-demo/pulls) has
the action on two pull requests to a fresh Phoenix app, one that passes and
one that fails.

When both branches ran with `--probe`, it also shows how the busiest
functions' share of the work and the queries' p95 changed, to point at the
code. The HTML report and the JSON of both branches are kept with the run.
Pull requests from forks get a read-only token, so there the comment step
fails, and the comparison is only in the job's log.

## Telling a change from noise

Timings move from run to run with no change to the code. Two things keep
that from failing builds:

  * `--repeat 3` runs the scenario three times after a warm-up run, and
    reports the median of each number, along with its range over the runs.
  * A timing only counts as slower when every run was over the limit. When
    only some were, it's marked "maybe", and the build doesn't fail.

The job's log has the checks against the base branch:

```
  baseline (stampede-base.json)
    FAIL   home p95 24.84ms, 24.59ms to 25.09ms over the runs, baseline 955µs, at most +20% (1.15ms), slower in every run
```

By default, every timing's p95 may get 20% slower, `max-regression`. Set a
limit of your own for a timing with a threshold relative to the base branch:

```elixir
thresholds: [{"channel.join", p95: "+10%"}, {"http.request", p95: 250}]
```

`{"channel.join", p95: "+10%"}` fails when every run's p95 was more than 10%
over the base branch's, and `{"http.request", p95: 250}` when the median p95
was over 250ms, whatever the base branch did. The app's own timings, the
`server.*` metrics, are only checked by thresholds, as they include work the
pull request may have moved there on purpose.

## By hand

The action runs `mix stampede.run` with options you can use anywhere:

```console
$ mix stampede.run loadtest/home.exs --repeat 3 --out main.json
$ git checkout my-branch
$ mix stampede.run loadtest/home.exs --repeat 3 --baseline main.json --max-regression 20
```

It exits with status 1 when a threshold fails, or a timing got slower than the
baseline in every run. `mix stampede.compare main.json branch.json` prints the
comparison on its own, as text or with `--format markdown`.

## Keeping the numbers steady

  * Run for 30 seconds or more. Short runs are mostly the first requests,
    which are slower while the server warms up, which the warm-up run helps
    with too.
  * Keep the load modest. The app and the load test share the CI machine,
    so a load test that takes all of its CPU slows down the app it measures.
  * `mix phx.server` runs the app in the `dev` environment, which is slower
    than `prod`, but slower on both branches alike. Start it with
    `MIX_ENV=prod` when your CI can, to get numbers closer to production.

## With ExUnit

Load tests written with `Stampede.ExUnit` fail the build the same way. Run
them with `mix test --only load` while the app is up. The server
still runs on its own, so the load tests measure the app rather than the
test sandbox, and the test environment needs its database, as for your other
tests. `mix stampede.compare` reads the files that `mix stampede.run --out`
writes, so keep `mix stampede.run` for comparing branches.

## The first load test

The first pull request that adds a load test has nothing to compare with,
since the base branch doesn't have it yet. No `base.json` is written then,
and the comparison is skipped. Likewise, `mix stampede.compare` skips the
scenarios that only one of the files has.
