#!/usr/bin/env bash
# The v1.5 checks at scale: what the delivery check, the probe and the
# profiler cost at 100,000 users in rooms of 100, and an hour at 50,000 with
# the probe and profiler on. About 2 h 15 min and $3 to $5, in ap-south-1.
#
#     ./l10.sh
#
# Every machine destroys itself after LIFETIME_MINUTES whatever happens, and
# ./down.sh at the end, or on any error, ends it all sooner.
set -euo pipefail
cd "$(dirname "$0")"
export SERVER_TYPE=${SERVER_TYPE:-r7g.2xlarge} LOADER_TYPE=${LOADER_TYPE:-r7g.xlarge}
export LOADERS=${LOADERS:-5} SOURCE_IPS=${SOURCE_IPS:-4} LIFETIME_MINUTES=${LIFETIME_MINUTES:-210}
trap './down.sh' EXIT

# REUSE=1 runs on the machines an earlier ./l10.sh launched, if they're
# still up, with the code copied to them again.
if [ -z "${REUSE:-}" ]; then ./up.sh; fi
./deploy.sh

# Each user says something every 60 to 120 seconds to a room of 100: about
# 1,100 messages a second, and 111,000 deliveries, at 100,000 users.
export PAUSE=60-120
NO_PROBE=1 LABEL=untracked LOAD_ENV="TRACK=0" ./run.sh rooms 100000 300 600
NO_PROBE=1 LABEL=tracked LOAD_ENV="TRACK=1" ./run.sh rooms 100000 300 600
LABEL=tracked-probe-profile LOAD_ENV="TRACK=1" ./run.sh rooms 100000 300 600 --profile

# The hour: 50,000 users, tracked, with the probe and the profiler.
LABEL=soak-probe-profile LOAD_ENV="TRACK=1" ./run.sh rooms 50000 300 3600 --profile-at 10m,20m,30m,40m,50m,60m
