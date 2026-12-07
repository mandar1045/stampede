defmodule Stampede.Result do
  @moduledoc """
  The outcome of `Stampede.run/2`.

    * `:scenario` - the scenario that ran
    * `:duration` - how long it ran, in milliseconds
    * `:metrics` - a map from each metric's name to its summary:
      * timings have `type: :timing`, `:count`, `:rate`, `:min`, `:mean`,
        `:p50`, `:p90`, `:p95`, `:p99` and `:max`, with times in milliseconds
      * counters have `type: :counter`, `:count` and `:rate`
      * checks have `type: :check`, `:count`, `:rate`, `:passed`, `:failed`
        and `:failed_rate`, the share of checks that failed
    * `:timeline` - one point per second of the run, each with the time it
      ends at (`:at`, in milliseconds), the number of busy `:vus`, the
      `:metrics` of that second alone, and how `:busy` the load test's
      schedulers were, from 0 to 1, on its busiest node. Above 0.9, the load
      test's own delays show up in its timings, and the summary says so.
    * `:thresholds` - one map per limit, with `:metric`, `:stat`, `:limit`,
      the `:value` it had and whether it `:passed?`
    * `:errors` - the iterations that failed, grouped by kind of error, with a
      `:message` and a `:count`, most frequent first
    * `:passed?` - whether every threshold passed, or for a run with
      `:find_limit`, whether it found a limit, at least `:min` if given
    * `:limit` - for a run with `:find_limit`, what it found: the highest
      load that passed as `:value`, `:by` (`:vus` or `:rate`), the step that
      failed as `:failed`, whether it got `:up_to?` the most it was asked to
      try without failing, and every step checked as `:steps`. Each step has
      its `:target`, the `:from` and `:to` of the step, ramp included, in
      milliseconds, the `:metrics` and `:thresholds` of that time, whether
      it `:passed?`, and how `:busy` the load test and the server
      (`:server_busy`, with `:probe`) were at most, from 0 to 1. `nil` for
      other runs.
    * `:server` - for a run with `:probe`, what the application's nodes
      looked like at their peak: the `:nodes`, those `:lost` during the run
      because they went down, how `:busy` their schedulers
      were, from 0 to 1, their `:memory` in bytes, their `:processes`, their
      `:run_queue`, and the longest message `:queues` seen. `nil` for other
      runs. Each second in the `:timeline` also has a `:server` with those
      numbers. It also has:
      * `:schedulers` - the share of the schedulers' time spent in each
        state, such as `:code`, `:gc`, `:other` and `:sleep`, on average
      * `:work` - which kinds of process did the work, as `:kinds`, each
        with its `:kind`, its `:share` of the reductions and the most
        `:processes` of it seen at once
      * `:profile` - with `:profile`, where the busiest processes were:
        the `:functions` that most of their work went to, each with its
        `:self` share, its `:total` share with what it called, its `:line`,
        and for Erlang's and Elixir's functions, the app's function that
        called it as `:caller`, along with the `:stacks` of a flame graph
      * `:queries` - the queries that took the most time, by their SQL,
        with their `:count`, `:rate` and timings, and Postgres's own numbers
        as `:postgres` when `pg_stat_statements` is there

      Each step of a `:find_limit` run has the same `:schedulers`, `:work`,
      `:profile` and `:queries` for its own time, its longest `:queues`, and
      how many seconds it `:profiled`, which its thresholds left out.
    * `:chaos` - for a run with `:chaos`, one map per action taken: when
      (`:at`, in milliseconds), the `:action` and its `:kind`, whether it
      worked (`:ok?`) and what it did (`:detail`), and, until the next action
      or for two minutes (`:seconds`), the connections dropped
      (`:disconnects`), the `:errors` and their most common `:error_kinds`,
      the `:rejoin` timings, the messages `:lost` and `:missed`, the p95 of
      the main timing, `:metric`, `:before` and `:after` it, and how long
      until the run was back to how it was (`:recovered_in`, in
      milliseconds, or `nil`). Each second an action was taken has its
      descriptions as `:chaos` in the `:timeline`. `nil` for other runs.
    * `:runs` - how many runs the result stands for, more than 1 with
      `:repeat`, whose numbers are then the medians of the runs. `:spread`
      has each timing's p50, p90, p95 and p99 over the runs, as
      `[min, max]`.
    * `:baseline` - for a run with `:baseline`, the `:checks` against it,
      each with its `:metric`, `:stat`, allowed `:change` in percent, the
      `:base` value, this run's `:value` and `:range`, the `:limit` and its
      `:status`: `"pass"`, `"slower"` when every run was over the limit,
      `"maybe_slower"` when only some were, or `"no_baseline"`. `:passed?`
      is false when one was slower. `nil` for other runs.

  Rates are per second.
  """

  defstruct [
    :scenario,
    :duration,
    metrics: %{},
    timeline: [],
    thresholds: [],
    errors: [],
    passed?: true,
    limit: nil,
    server: nil,
    chaos: nil,
    runs: 1,
    spread: nil,
    baseline: nil
  ]

  @type t :: %__MODULE__{
          scenario: module(),
          duration: non_neg_integer(),
          metrics: %{optional(String.t()) => map()},
          timeline: [
            %{
              required(:at) => non_neg_integer(),
              required(:vus) => non_neg_integer(),
              required(:busy) => float(),
              required(:metrics) => map(),
              optional(:server) => map()
            }
          ],
          thresholds: [map()],
          errors: [%{message: String.t(), count: pos_integer()}],
          passed?: boolean(),
          limit: map() | nil,
          server: map() | nil,
          chaos: [map()] | nil,
          runs: pos_integer(),
          spread: map() | nil,
          baseline: map() | nil
        }

  @doc false
  def new(scenario, duration, summary, thresholds, timeline \\ []) do
    %__MODULE__{
      scenario: scenario,
      duration: duration,
      metrics: summary.metrics,
      timeline: timeline,
      errors: summary.errors,
      thresholds: thresholds,
      passed?: Enum.all?(thresholds, & &1.passed?)
    }
  end
end
