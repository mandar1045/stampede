#!/usr/bin/env bash
# node.sh NAME PORT: one dev node of the cluster, such as `./node.sh rtA 4000`.
# The nodes find each other through the database they share.
set -euo pipefail
. "$(dirname "$0")/env.sh"
cd "$REALTIME_DIR"
PORT=$2 exec mise exec erlang@28.5.0.4 elixir@1.19.5-otp-28 -- \
  elixir --name "$1@127.0.0.1" --cookie stampede-rt -S mix phx.server
