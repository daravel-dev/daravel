#!/bin/sh
# Serves the application on 127.0.0.1:$PORT with WORKERS Tokio worker
# threads. The settings are the framework's own environment variables;
# bench/laravel/compare.sh may also pass Laravel's names for the database
# and the cache store, which are translated here.
set -e

: "${APP_ENV:=production}" "${APP_DEBUG:=false}" "${APP_URL:=http://127.0.0.1}"
: "${LOG_CHANNEL:=stderr}" "${LOG_LEVEL:=error}" "${BCRYPT_ROUNDS:=10}"
# The bench's throwaway key, the same 32 bytes as Daravel's in
# bin/bench.dart, not a secret.
: "${APP_KEY:=base64:$(head -c 32 /dev/zero | tr '\0' '\7' | base64)}"
export APP_ENV APP_DEBUG APP_URL APP_KEY LOG_CHANNEL LOG_LEVEL BCRYPT_ROUNDS

export SERVER_HOST=127.0.0.1 SERVER_PORT="${PORT:-8000}"

# The framework starts Tokio's multi-thread runtime with its defaults, so
# the number of worker threads is Tokio's TOKIO_WORKER_THREADS (otherwise
# one per core the container may use). Blocking work (bcrypt) runs on
# Tokio's blocking pool, outside these threads, as Daravel's hashing runs
# outside its request isolates.
export TOKIO_WORKER_THREADS="${WORKERS:-1}"

# The database: DB_CONNECTION=pgsql with DB_URL=pgsql://..., or the SQLite
# file DB_DATABASE with the settings Daravel's and Laravel's drivers use
# (WAL, NORMAL sync, wait 5 s for locks). DB_MAX_CONNECTIONS, when given,
# sizes the pool; the framework's default is 10 for the whole process.
# DB_TIME_PRECISION=0: the tables Daravel creates hold whole seconds, and the
# framework's default of microseconds would have PostgreSQL round them.
export DB_TIME_PRECISION="${DB_TIME_PRECISION:-0}"
case "${DB_CONNECTION:-sqlite}" in
  pgsql | postgres)
    export DB_CONNECTION=postgres DATABASE_URL="postgres://${DB_URL#*://}" ;;
  sqlite)
    export DATABASE_URL="sqlite://${DB_DATABASE:-/data/bench.sqlite}?journal_mode=wal&synchronous=normal&busy_timeout=5000" ;;
  *)
    echo "DB_CONNECTION=$DB_CONNECTION is not one of sqlite, pgsql." >&2
    exit 1 ;;
esac

# Laravel's `array` store is the framework's `memory` store: in the process,
# gone when it stops.
[ "${CACHE_STORE:-array}" = array ] && CACHE_STORE=memory
[ "${BENCH_CACHE_STORE:-array}" = array ] && BENCH_CACHE_STORE=memory
export CACHE_STORE BENCH_CACHE_STORE
# CACHE_STORE=redis: Laravel names the server by REDIS_HOST and REDIS_PORT.
if [ -n "${REDIS_HOST:-}" ] && [ -z "${REDIS_URL:-}" ]; then
  export REDIS_URL="redis://$REDIS_HOST:${REDIS_PORT:-6379}"
fi
# Settings of Laravel that mean nothing here, or name a driver this
# framework calls otherwise; the application has no session and no queue.
unset SESSION_DRIVER QUEUE_CONNECTION DB_URL DB_DATABASE REDIS_HOST REDIS_PORT REDIS_CLIENT

exec bench-laravel-rust
