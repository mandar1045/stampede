#!/bin/bash
cd "$(dirname "$0")"
SECRET=${SECRET_KEY_BASE:-$(mix phx.gen.secret)}
exec taskset -c 0-5 env MIX_ENV=prod DATABASE_URL=ecto://postgres:postgres@localhost:55432/postapp_dev SECRET_KEY_BASE=$SECRET PHX_SERVER=true PORT=${PORT:-4100} elixir --name ${NODE:-app}@127.0.0.1 --cookie secret -S mix phx.server
