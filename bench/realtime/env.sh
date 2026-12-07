# Sourced by setup.sh and node.sh: a Realtime checkout with databases of its
# own, apart from any other checkout's. Set REALTIME_DIR to use another one.
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
export REALTIME_DIR=${REALTIME_DIR:-$here/realtime}
export TENANT=stampede DB_PORT=55442 TENANT_DB_PORT=55443
export POSTGRES_IMAGE=${POSTGRES_IMAGE:-supabase/postgres:17.12.0.005}
export API_JWT_SECRET=dev DB_ENC_KEY=1234567890123456 METRICS_JWT_SECRET=dev REGION=us-east-1
export DASHBOARD_USER=admin DASHBOARD_PASSWORD=admin MIX_ENV=dev
# The versions Realtime's mise.toml asks for.
rt() { mise exec erlang@28.5.0.4 elixir@1.19.5-otp-28 -- "$@"; }
