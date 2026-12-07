#!/usr/bin/env bash
# Clones Supabase Realtime, if it isn't there, and makes it ready to run as
# two dev nodes: its databases on ports 55442 and 55443, under compose
# projects of their own, and a tenant called `stampede` with the per-tenant
# limits raised, as they protect a shared service.
set -euo pipefail
. "$(dirname "$0")/env.sh"

[ -d "$REALTIME_DIR" ] || git clone --depth 50 https://github.com/supabase/realtime.git "$REALTIME_DIR"
cd "$REALTIME_DIR"

COMPOSE_PROJECT_NAME=stampede-realtime-db docker compose -f compose.realtime-db.yml up -d --wait
rt mix deps.get
rt mix ecto.create --quiet
rt mix ecto.migrate

tenant="docker compose -f compose.tenant-db.yml"
COMPOSE_PROJECT_NAME=tenant-stampede $tenant up -d --wait --wait-timeout 300
COMPOSE_PROJECT_NAME=tenant-stampede $tenant run --rm tenant_db_bootstrap
rt mix seed
rt mix compile

db=$(docker ps -q --filter label=com.docker.compose.project=stampede-realtime-db)
docker exec "$db" psql -U supabase_admin -d postgres -c "
  update public.tenants set max_concurrent_users = 100000, max_events_per_second = 1000000,
    max_joins_per_second = 100000, max_bytes_per_second = 2000000000,
    max_presence_events_per_second = 100000
  where external_id = 'stampede'"
