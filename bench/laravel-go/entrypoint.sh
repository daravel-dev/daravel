#!/bin/sh
# WORKERS: the threads that run Go code at once (GOMAXPROCS), as WORKERS
# isolates run Daravel and WORKERS workers run Octane. Go's own default is
# every core the container may use.
# The database comes as bench/laravel gets it: SQLite at DB_DATABASE, or
# DB_CONNECTION=pgsql with DB_URL=pgsql://user:secret@host:port/database.
set -e
cd /srv/app
export GOMAXPROCS="${WORKERS:-1}"
export SERVER_HOST=127.0.0.1 SERVER_PORT="${PORT:-8000}"
export APP_ENV="${APP_ENV:-production}" APP_DEBUG="${APP_DEBUG:-false}"
# In production Laravel Go answers only requests for APP_URL's host.
export APP_URL="${APP_URL:-http://127.0.0.1}"
export LOG_CHANNEL="${LOG_CHANNEL:-stderr}" LOG_LEVEL="${LOG_LEVEL:-error}"
# The cost of the seeded hashes: with another, a login would hash the
# password again and write it to the database.
export BCRYPT_ROUNDS="${BCRYPT_ROUNDS:-10}"
export QUEUE_CONNECTION="${QUEUE_CONNECTION:-sync}"
# The seeded tables keep whole seconds (timestamp(0) on PostgreSQL), as
# Daravel and Laravel write them; Laravel Go writes microseconds by default.
export DB_TIME_PRECISION="${DB_TIME_PRECISION:-0}"
case "${DB_CONNECTION:-sqlite}" in
  sqlite) export DATABASE_URL="sqlite://${DB_DATABASE:-/data/bench.sqlite}" ;;
  pgsql) export DATABASE_URL="postgres://${DB_URL#pgsql://}" ;;
  *)
    echo "DB_CONNECTION=$DB_CONNECTION: only sqlite and pgsql are set up." >&2
    exit 1 ;;
esac
# Laravel Go reads DB_CONNECTION as the name of a connection of its own.
unset DB_CONNECTION DB_URL DB_DATABASE
# Redis, for CACHE_STORE=redis (the rate limiter's counts) and
# BENCH_CACHE_STORE=redis (scenario 14's cache), also as bench/laravel gets
# it.
if [ -n "${REDIS_HOST:-}" ]; then
  export REDIS_URL="redis://$REDIS_HOST:${REDIS_PORT:-6379}"
fi
exec ./app
