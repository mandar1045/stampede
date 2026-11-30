#!/usr/bin/env bash
# Load tests one commit: checks it out, starts the app in the background,
# waits for it, runs the scenario, and stops the app. Used by action.yml, and
# with the same environment, by hand.
#
#   ci/run.sh base <sha>  writes stampede-base.json
#   ci/run.sh head <sha>  writes stampede-head.json and stampede-report.html,
#                         against stampede-base.json if there is one
set -uo pipefail

which=$1
sha=$2

git checkout --quiet "$sha"

if [ ! -f "$STAMPEDE_SCENARIO" ]; then
  echo "$STAMPEDE_SCENARIO isn't on this commit, so there's nothing to run"
  [ "$which" = head ] && echo "passed=false" >> "${GITHUB_OUTPUT:-/dev/null}"
  exit 0
fi

mix deps.get
if [ -n "${STAMPEDE_SETUP:-}" ]; then bash -c "$STAMPEDE_SETUP"; fi

# In a session of its own, so stopping it stops everything it started.
setsid bash -c "$STAMPEDE_START" > "stampede-$which-server.log" 2>&1 &
server=$!
trap 'kill -- -"$server" 2>/dev/null; wait "$server" 2>/dev/null' EXIT

for _ in $(seq 1 180); do
  curl -sf -o /dev/null "$STAMPEDE_READY_URL" && break
  sleep 1
done

args=(--out "stampede-$which.json" --repeat "${STAMPEDE_REPEAT:-3}")

if [ "$which" = head ]; then
  args+=(--html stampede-report.html --max-regression "${STAMPEDE_MAX_REGRESSION:-20}")
  if [ -f stampede-base.json ]; then args+=(--baseline stampede-base.json); fi
fi

# shellcheck disable=SC2086
mix stampede.run "$STAMPEDE_SCENARIO" "${args[@]}" ${STAMPEDE_ARGS:-}
status=$?

if [ "$which" = head ]; then
  if [ "$status" = 0 ]; then passed=true; else passed=false; fi
  echo "passed=$passed" >> "${GITHUB_OUTPUT:-/dev/null}"
fi

# A base branch that doesn't hold its thresholds still has numbers to compare.
exit 0
