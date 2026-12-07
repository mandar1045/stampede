#!/usr/bin/env bash
# Runs a scenario from the loaders against the server and downloads what it
# measured to ../results.
#
#     ./run.sh channels 1000000 600 300    # scenario, VUs, ramp and hold in seconds
#
# Anything after the hold goes to mix stampede.run, and PAUSE and STEP_RAMP
# (see load/lib/load.ex) are passed on to the loaders:
#
#     PAUSE=120-240 STEP_RAMP=100 ./run.sh channels 0 0 0 --find-limit \
#       --start 100000 --step 100000 --up-to 800000 --hold 60s
set -euo pipefail
source "$(dirname "$0")/config.sh"

scenario=${1:?usage: ./run.sh channels|live VUS RAMP HOLD}
vus=${2:-1000}
ramp=${3:-60}
hold=${4:-60}
stampede_args=("${@:5}")
# NO_PROBE=1 runs without watching the app, to compare what watching costs.
load_env="PAUSE=${PAUSE:-30-60} ${STEP_RAMP:+STEP_RAMP=$STEP_RAMP} ${LOAD_ENV:-}"
# LABEL tells runs of the same scenario apart, such as tracked and untracked.
name="$(date -u +%Y%m%d-%H%M)-$scenario-$vus${LABEL:+-$LABEL}"
mkdir -p "$RESULTS/$name"

read -r _ _ server_public server_private _ < <(nodes server)
probe_flag="--probe app@$server_private"
if [ -n "${NO_PROBE:-}" ]; then probe_flag=""; fi
mapfile -t loaders < <(nodes loader)
[ -f "$STATE/cookie" ] || head -c 32 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' > "$STATE/cookie"
cookie=$(cat "$STATE/cookie")
# Without busy waiting, the CPU the machines report is the work they did:
# idle schedulers otherwise spin, which shows up as CPU use.
no_spin="+sbwt none +sbwtdcpu none +sbwtdio none"
erl_flags="+P 10000000 $no_spin -kernel inet_dist_listen_min 9100 inet_dist_listen_max 9110"

# Stops what an earlier run left on a machine. This is a command of its own,
# with brackets in the patterns, so pkill can't match the shell running it.
# An app that held hundreds of thousands of connections can take most of an
# hour to stop, so after a minute it's killed.
stop_old() {
  local beams='[m]ix run --no-halt|[s]tampede.run|[p]hx.server'
  on "$1" "pkill -f '[m]onitor.sh'; pkill -f '$beams'
    for _ in \$(seq 60); do pgrep -f '$beams' > /dev/null || break; sleep 1; done
    pkill -9 -f '$beams'; true"
}

start_monitor() {
  on "$1" 'setsid nohup stampede/bench/million/aws/monitor.sh > monitor.csv 2>&1 < /dev/null &'
}

# A fresh app for every run, so its memory is measured from the start.
echo "Starting the app on $server_private"
stop_old "$server_public"
start_monitor "$server_public"
secret=$(head -c 64 /dev/urandom | base64 -w0)
# APP picks the app, and APP_ENV adds to its environment, such as a DATABASE_URL.
on "$server_public" "cd stampede/bench/million/${APP:-app} || exit 1; MIX_ENV=prod PHX_SERVER=true PORT=4000 \
  PHX_HOST=$server_private LOG_LEVEL=warning SECRET_KEY_BASE=$secret ${APP_ENV:-} \
  setsid nohup elixir --name app@$server_private --cookie $cookie --erl '$erl_flags' -S mix phx.server \
  > ~/server.log 2>&1 < /dev/null &"
for _ in $(seq 60); do
  on "$server_public" 'ss -ltn | grep -q ":4000 "' && break
  sleep 2
done
if ! on "$server_public" 'ss -ltn | grep -q ":4000 "'; then
  echo "The app didn't start:"
  on "$server_public" 'tail -20 server.log'
  exit 1
fi

# Every loader but the first runs a node that waits for VUs, connecting from
# its own extra addresses. The first runs the test.
workers=()
for loader in "${loaders[@]:1}"; do
  read -r _ _ public private extra <<< "$loader"
  workers+=("load@$private")
  stop_old "$public"
  start_monitor "$public"
  on "$public" "cd stampede/bench/million/load || exit 1; $load_env SOURCE_IPS=$extra SERVER=$server_private:4000 \
      setsid nohup elixir --name load@$private --cookie $cookie --erl '$erl_flags' -S mix run --no-halt \
      > ~/worker.log 2>&1 < /dev/null &"
done
sleep 15

# PROOF=1 also keeps proof as it runs: the kernel's socket and memory counts on the
# server, a video of the live dashboard, and a recording of the terminal. Videos go in
# drafts/proof, which is private.
proof_out="$HERE/../../../drafts/proof/$name"
dashboard_flag=""
if [ -n "${PROOF:-}" ]; then
  mkdir -p "$proof_out"
  dashboard_flag="--dashboard"
  on "$server_public" "setsid nohup bash -c 'while :; do date -u +%FT%TZ; ss -s | sed -n 1,2p; free -m | sed -n 2p; echo; sleep 10; done' > sockets.log 2>&1 < /dev/null &"
fi

read -r _ _ public private extra <<< "${loaders[0]}"
nodes_flag=$(IFS=,; echo "${workers[*]}")
echo "Running $scenario: $vus VUs, ${ramp}s ramp, ${hold}s hold, from ${#loaders[@]} loaders"
stop_old "$public"
start_monitor "$public"
on "$public" "rm -f run.log results.json report.html
  cd stampede/bench/million/load || exit 1; $load_env SOURCE_IPS=$extra SERVER=$server_private:4000 VUS=$vus RAMP=$ramp HOLD=$hold \
    setsid nohup elixir --name load@$private --cookie $cookie --erl '$erl_flags' \
    -S mix stampede.run loadtest/$scenario.exs ${nodes_flag:+--nodes $nodes_flag} \
    $probe_flag $dashboard_flag ${stampede_args[*]} --out ~/results.json --html ~/report.html > ~/run.log 2>&1 < /dev/null &"

sleep 20
if [ -n "${PROOF:-}" ]; then
  ssh "${SSH_OPTS[@]}" -f -N -L 14040:127.0.0.1:4040 "ubuntu@$public"
  "$HERE/../proof/record.py" "http://127.0.0.1:14040" "$proof_out/stampede-dashboard" "${PROOF_SECONDS:-5400}" --port 2871 --every 2 --height "${PROOF_HEIGHT:-1900}" > "$proof_out/recorder.log" 2>&1 &
  recorder=$!
  # A real recording of the terminal, to replay with scriptreplay.
  follow='tail -n +1 -F run.log & tailing=$!
    while pgrep -f "[s]tampede.run" > /dev/null; do sleep 5; done
    sleep 3; kill $tailing'
  script -q -T "$proof_out/terminal.timing" -c "$(printf '%q ' ssh "${SSH_OPTS[@]}" "ubuntu@$public" "$follow")" \
    "$proof_out/terminal.typescript" > /dev/null
  kill -TERM "$recorder" 2>/dev/null; wait "$recorder" 2>/dev/null
  pkill -f '[s]sh.*-L 14040:127.0.0.1:4040' || true
  on "$server_public" "pkill -f '[w]hile :; do date'; true"
  on "$server_public" 'cat sockets.log' > "$RESULTS/$name/sockets.log"
else
  # Follows the run, a line every 30 seconds, until its summary is printed.
  # ssh exits 255 when it can't reach the machine, which says nothing about
  # the run: one such blip once ended a run here halfway. So it asks again,
  # for up to 10 minutes, and only pgrep finding nothing ends the wait.
  misses=0
  while :; do
    status=0
    on "$public" 'pgrep -f "[s]tampede.run" > /dev/null' || status=$?
    if [ "$status" = 255 ]; then
      misses=$((misses + 1))
      echo "  can't reach $public ($misses), trying again"
      [ "$misses" -lt 20 ] || break
    elif [ "$status" != 0 ]; then
      break
    else
      misses=0
      on "$public" 'tail -1 run.log' || true
    fi
    sleep 30
  done
fi
on "$public" 'cat run.log' > "$RESULTS/$name/run.log"
tail -20 "$RESULTS/$name/run.log"

scp -q "${SSH_OPTS[@]}" "ubuntu@$public:results.json" "ubuntu@$public:report.html" "$RESULTS/$name/" || true
on "$server_public" 'cat monitor.csv' > "$RESULTS/$name/server-monitor.csv"
on "$server_public" 'tail -300 server.log' > "$RESULTS/$name/server.log"
for loader in "${loaders[@]}"; do
  read -r _ _ public private _ <<< "$loader"
  on "$public" 'cat monitor.csv' > "$RESULTS/$name/loader-$private-monitor.csv"
  stop_old "$public"
done
stop_old "$server_public"
echo "Results in $RESULTS/$name"
