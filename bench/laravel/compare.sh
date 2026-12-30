#!/usr/bin/env bash
# Daravel vs Laravel (PHP, Go and Rust) on the same machine, database and
# load generator.
#
#   bash bench/laravel/compare.sh            # from the repository root, Linux + Docker
#   SCENARIOS=6 bash bench/laravel/compare.sh  # only login
#   CONNECTIONS=16,64,256 WORKER_COUNTS=4 bash bench/laravel/compare.sh
#                                    # a saturation curve, 4 workers only
#   DB=pgsql bash bench/laravel/compare.sh     # PostgreSQL instead of SQLite
#   CONTENDERS= bash bench/laravel/compare.sh  # Daravel and Laravel PHP only
#
# Every server runs pinned to SERVER_CPUS and the load generator to
# CLIENT_CPUS, so they never share a core. Daravel runs from an AOT build in
# the dart image; Laravel runs in bench/laravel/Dockerfile (Laravel 12, PHP
# 8.4, OPcache) as Octane on FrankenPHP and as classic FrankenPHP (one
# bootstrap per request, like php-fpm). All use one database, seeded by
# Daravel, whose bcrypt hashes Laravel verifies as they are: SQLite, or with
# DB=pgsql a fresh PostgreSQL container (PG_IMAGE) on the servers' cores,
# as a database on the same machine would be.
#
# ENGINES names the HTTP engines Daravel is measured with: io (dart:io, its
# default) and native (daravel_native). BEFORE=v1.27.15 measures that tag of
# this repository too, on the same machine with the same load generator and
# Dart SDK, so that a report can say what changed since then.
#
# ROTATE=n starts with the n-th server and goes round, for repeated runs; with
# CONTROL=1 Daravel on dart:io is measured once more before all others and
# after them, for how much two measurements of one server differ.
#
# KEEP_BUILD=1 measures what the last compare.sh copied to WORK and built
# there, instead of the working tree: for repeated runs.
#
# CONTENDERS names the other servers measured on that database, each built
# from bench/<name>/Dockerfile: Laravel's frameworks for Go (laravel-go) and
# for Rust (laravel-rust), both betas, at the versions their directories pin.
set -euo pipefail

DURATION=${DURATION:-10}
WORKERS=${WORKERS:-4}
# Worker counts measured for Daravel, Octane and the contenders; classic
# runs WORKERS.
if [ "$WORKERS" = 1 ]; then
  WORKER_COUNTS=${WORKER_COUNTS:-1}
else
  WORKER_COUNTS=${WORKER_COUNTS:-1,$WORKERS}
fi
CONTENDERS=${CONTENDERS-laravel-go,laravel-rust}
ENGINES=${ENGINES:-io,native}
BEFORE=${BEFORE:-}
ROTATE=${ROTATE:-0}
CONTROL=${CONTROL:-}
KEEP_BUILD=${KEEP_BUILD:-}
CONNECTIONS=${CONNECTIONS:-64}
DART_IMAGE=${DART_IMAGE:-dart:stable}
SCENARIOS=${SCENARIOS:-1,2,3,4,5,6,14}
DB=${DB:-sqlite}
PG_IMAGE=${PG_IMAGE:-postgres:17}
PG_PORT=18632
# Daravel's PostgreSQL pool per isolate (PG_POOL=8 for the pool-size
# explainer of scenario 14, not a headline).
PG_POOL=${PG_POOL:-4}
SERVER_CPUS=${SERVER_CPUS:-0-3}
CLIENT_CPUS=${CLIENT_CPUS:-4-11}
WORK=${WORK:-$HOME/daravel-bench}
PORT=18600
REPO=$(cd "$(dirname "$0")/../.." && pwd)

mkdir -p "$WORK/data" "$WORK/pub-cache"
if [ ! -x "$WORK/src/bench/build/server/bundle/bin/server" ]; then
  KEEP_BUILD=""
fi
# The containers run as root, so their files are removed by one too.
if [ -n "$KEEP_BUILD" ]; then
  docker run --rm -v "$WORK:/w" "$DART_IMAGE" rm -rf /w/data >/dev/null
else
  docker run --rm -v "$WORK:/w" "$DART_IMAGE" rm -rf /w/src /w/data >/dev/null
fi
mkdir -p "$WORK/data"
mkdir -p "$WORK/src"
# A copy of the working tree, so the container's `pub get` never touches the
# checkout's .dart_tool.
if [ -z "$KEEP_BUILD" ]; then
  tar -C "$REPO" --exclude=.git --exclude=.dart_tool --exclude=build \
    --exclude='docs/reviews' --exclude='docs/external-reviews' \
    --exclude='bench/results' -cf - . |
    tar -C "$WORK/src" -xf -
fi

docker build --network=host -q -t daravel-bench-laravel "$REPO/bench/laravel" >/dev/null
for contender in ${CONTENDERS//,/ }; do
  docker build --network=host -q -t "daravel-bench-$contender" "$REPO/bench/$contender" >/dev/null
done

# Every container of a server, a database or the load generator gets the
# same open-file limit: Docker's default soft limit of 1024 is below what a
# server needs at 1024 connections (its sockets, its database files).
NOFILE=${NOFILE:-65536:524288}

# DART_MOUNTS: more `docker run` arguments of the next dart_run.
DART_MOUNTS=()
dart_run() {
  docker run --rm --network host --ulimit nofile="$NOFILE" "${DARAVEL_ENV[@]}" ${DART_MOUNTS[@]+"${DART_MOUNTS[@]}"} \
    -v "$WORK/src:/src" -v "$WORK/data:/data" -v "$WORK/pub-cache:/root/.pub-cache" \
    -w /src/bench "$DART_IMAGE" sh -c "$1"
}

# The database both sides use: Daravel's flag, Laravel's environment.
DARAVEL_DB="--database=/data/bench.sqlite"
LARAVEL_DB=""
if [ "$DB" = pgsql ]; then
  # A throwaway server, its own port and container, recreated for each run.
  docker rm -f daravel-bench-postgres >/dev/null 2>&1 || true
  docker run -d --name daravel-bench-postgres --network host --ulimit nofile="$NOFILE" \
    --cpuset-cpus="$SERVER_CPUS" -e POSTGRES_USER=bench -e POSTGRES_PASSWORD=bench \
    -e POSTGRES_DB=bench "$PG_IMAGE" -p "$PG_PORT" -c max_connections=300 \
    -c listen_addresses=127.0.0.1 >/dev/null
  trap 'docker rm -f daravel-bench-postgres >/dev/null 2>&1 || true' EXIT
  for _ in $(seq 1 120); do
    if docker exec daravel-bench-postgres pg_isready -q -h 127.0.0.1 -p "$PG_PORT" -U bench; then
      break
    fi
    sleep 0.5
  done
  URL="pgsql://bench:bench@127.0.0.1:$PG_PORT/bench"
  # Daravel: a pool of 4 per isolate; Laravel: one connection per worker or
  # per request, as PHP has.
  DARAVEL_DB="--db-url='$URL?pool=$PG_POOL'"
  LARAVEL_DB="-e DB_CONNECTION=pgsql -e DB_URL=$URL"
fi


# Scenario 14's cache and rate limiter (Blueprint #141 K0):
#   CACHE_VARIANT=process: Daravel's `process` store (shared by its isolates
#     through the coordinator) against Laravel's `array` store (per worker);
#   CACHE_VARIANT=redis: both on one Redis (REDIS_IMAGE, port 18679, on the
#     servers' cores), cache and limiter alike.
# SANCTUM_LAST_USED_AT (true, Sanctum's default): Sanctum saves last_used_at
# on every request, and Eloquent sends the UPDATE only when the time differs
# to the second from the row it read; Daravel writes it when the row has no
# time yet or its time is a minute or more old. Requests that read the row
# at the same moment each write it (bench/README.md has the counts).
# The contenders get the same variable and the same Redis; their cache store
# in the process variant is their own default, in memory.
CACHE_VARIANT=${CACHE_VARIANT:-process}
REDIS_IMAGE=${REDIS_IMAGE:-redis:7}
REDIS_PORT=18679
DARAVEL_ENV=(-e BENCH_CACHE_STORE=process)
LARAVEL_ENV=(-e BENCH_CACHE_STORE=array -e SANCTUM_LAST_USED_AT="${SANCTUM_LAST_USED_AT:-true}")
CONTENDER_ENV=(-e SANCTUM_LAST_USED_AT="${SANCTUM_LAST_USED_AT:-true}")
if [ "$CACHE_VARIANT" = redis ]; then
  docker rm -f daravel-bench-redis >/dev/null 2>&1 || true
  docker run -d --name daravel-bench-redis --network host --ulimit nofile="$NOFILE" --cpuset-cpus="$SERVER_CPUS" \
    "$REDIS_IMAGE" redis-server --bind 127.0.0.1 --port "$REDIS_PORT" --save '' \
    --appendonly no >/dev/null
  trap 'docker rm -f daravel-bench-redis daravel-bench-postgres >/dev/null 2>&1 || true' EXIT
  DARAVEL_ENV=(-e REDIS_HOST=127.0.0.1 -e REDIS_PORT=$REDIS_PORT -e BENCH_CACHE_STORE=redis -e CACHE_LIMITER=redis)
  LARAVEL_ENV=(-e REDIS_HOST=127.0.0.1 -e REDIS_PORT=$REDIS_PORT -e REDIS_CLIENT=phpredis
    -e BENCH_CACHE_STORE=redis -e CACHE_STORE=redis -e SANCTUM_LAST_USED_AT="${SANCTUM_LAST_USED_AT:-true}")
  CONTENDER_ENV=(-e REDIS_HOST=127.0.0.1 -e REDIS_PORT=$REDIS_PORT
    -e BENCH_CACHE_STORE=redis -e CACHE_STORE=redis -e SANCTUM_LAST_USED_AT="${SANCTUM_LAST_USED_AT:-true}")
fi
# The AOT build of Daravel (not with --skip-build) and the database both sides
# use, made anew. Before every server too, so that each finds the same rows.
seed() { # --skip-build, or nothing
  dart_run "dart run bin/bench.dart --seed-only $* $DARAVEL_DB"
}

daravel() { # engine workers scenarios file
  echo "== Daravel, $1 (isolates $2, cores $SERVER_CPUS, $DB)"
  dart_run "taskset -c $CLIENT_CPUS dart run bin/bench.dart $DARAVEL_DB \
    --engine=$1 --skip-build --server-cpus=$SERVER_CPUS --isolates=$2 \
    --duration=$DURATION --scenarios=$3 --connections=$CONNECTIONS \
    --overload-connections=${OVERLOAD_CONNECTIONS:-512} --max-in-flight=${MAX_IN_FLIGHT:-32} \
    --max-queue-delay=${MAX_QUEUE_DELAY:-50} --out=/data/$4.json"
}

# LARAVEL_BASE_ENV: Laravel's settings, the same for every Laravel
# container of the benchmark (public.sh starts one of its own for oha).
# shellcheck source=bench/laravel/env.sh
. "$REPO/bench/laravel/env.sh"

# Measures the server in container $1 as target $2 with $3 workers ($4 is
# how the failure message names it), then removes the container.
measure() { # container target workers description
  # Fail fast, with the server's log, when it never answers /up (a missing
  # setting makes Octane exit on boot, and the load would only see errors).
  local up=""
  for _ in $(seq 1 120); do
    up=$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$PORT/up" || true)
    [ "$up" = 200 ] && break
    # Exited already: its log says why.
    [ "$(docker inspect --format '{{.State.Running}}' "$1" 2>/dev/null)" = true ] || break
    sleep 0.5
  done
  if [ "$up" != 200 ]; then
    echo "$2 ($4) does not answer /up (last status: ${up:-none}):" >&2
    docker logs --tail 40 "$1" >&2 || true
    docker rm -f "$1" >/dev/null 2>&1 || true
    exit 1
  fi
  # The container's cgroup (cgroup v2), read for the CPU time the server
  # uses under load; without it the results have no `server_cores`.
  local id cgroup cpu=""
  id=$(docker inspect --format '{{.Id}}' "$1")
  cgroup=$(find /sys/fs/cgroup -maxdepth 4 -type d \
    \( -name "docker-$id.scope" -o -name "$id" \) -print -quit 2>/dev/null || true)
  DART_MOUNTS=()
  if [ -n "$cgroup" ] && [ -r "$cgroup/cpu.stat" ]; then
    DART_MOUNTS=(-v "$cgroup:/server-cgroup:ro")
    cpu="--external-cpu=/server-cgroup/cpu.stat"
  fi
  dart_run "taskset -c $CLIENT_CPUS dart run bin/bench.dart --external=$2:$PORT $cpu \
    --isolates=$3 --duration=$DURATION --scenarios=$SCENARIOS \
    --connections=$CONNECTIONS --out=/data/$2-$3.json"
  DART_MOUNTS=()
  docker rm -f "$1" >/dev/null
}

laravel() { # name mode workers
  docker rm -f daravel-bench-laravel-run >/dev/null 2>&1 || true
  docker run -d --name daravel-bench-laravel-run --network host --ulimit nofile="$NOFILE" \
    --cpuset-cpus="$SERVER_CPUS" -v "$WORK/data:/data" "${LARAVEL_BASE_ENV[@]}" \
    $LARAVEL_DB "${LARAVEL_ENV[@]}" \
    -e MODE="$2" -e WORKERS="$3" -e PORT=$PORT daravel-bench-laravel >/dev/null
  measure daravel-bench-laravel-run "$1" "$3" "$2, $3 workers"
}

# A contender gets the database as Laravel does (DB_CONNECTION and DB_URL,
# or the SQLite file at /data/bench.sqlite) and none of Laravel PHP's other
# settings: its entrypoint sets its own.
contender() { # name workers
  docker rm -f "daravel-bench-$1-run" >/dev/null 2>&1 || true
  docker run -d --name "daravel-bench-$1-run" --network host --ulimit nofile="$NOFILE" \
    --cpuset-cpus="$SERVER_CPUS" -v "$WORK/data:/data" \
    $LARAVEL_DB "${CONTENDER_ENV[@]}" \
    -e WORKERS="$2" -e PORT=$PORT "daravel-bench-$1" >/dev/null
  measure "daravel-bench-$1-run" "$1" "$2" "$2 workers"
}

if [ -n "$BEFORE" ]; then
  # Kept between runs, for this tag and this Dart SDK.
  BEFORE_TREE="$WORK/before-$BEFORE-$(docker image inspect --format '{{.Id}}' "$DART_IMAGE" | tail -c 13)"
  if [ ! -x "$BEFORE_TREE/bench/build/server/bundle/bin/server" ]; then
    echo "== Building Daravel $BEFORE"
    mkdir -p "$BEFORE_TREE"
    git -C "$REPO" archive "$BEFORE" | tar -C "$BEFORE_TREE" -xf -
    docker run --rm --network host -v "$BEFORE_TREE:/src" \
      -v "$WORK/pub-cache:/root/.pub-cache" -w /src/bench "$DART_IMAGE" \
      sh -c 'dart pub get >/dev/null && dart build cli -t bin/server.dart -o build/server'
  fi
fi

# An earlier version, built from its tag and served by its own harness; the
# load comes from the present one, as for every other server. Its database is
# its own, since its tables are.
before() { # workers
  local db="--database=/data/before.sqlite" SCENARIOS=$SCENARIOS
  # The route of scenario 14 is younger than some tags: without it every
  # request would count as an error.
  if ! grep -q "'/session'" "$BEFORE_TREE/bench/lib/bench_app.dart"; then
    SCENARIOS=$(tr ',' '\n' <<<"$SCENARIOS" | sed '/^14$/d' | paste -sd,)
    [ -n "$SCENARIOS" ] || return 0
  fi
  if [ "$DB" = pgsql ]; then
    docker exec daravel-bench-postgres sh -c "dropdb --if-exists --force -p $PG_PORT -U bench before &&
      createdb -p $PG_PORT -U bench before" >/dev/null
    db="--db-url=pgsql://bench:bench@127.0.0.1:$PG_PORT/before?pool=$PG_POOL"
  fi
  docker rm -f daravel-bench-before-run >/dev/null 2>&1 || true
  docker run -d --name daravel-bench-before-run --network host --ulimit nofile="$NOFILE" \
    -v "$BEFORE_TREE:/src" -v "$WORK/data:/data" -v "$WORK/pub-cache:/root/.pub-cache" \
    -w /src/bench "$DART_IMAGE" dart run bin/bench.dart --serve --skip-build "$db" \
    --server-cpus="$SERVER_CPUS" --isolates="$1" --port="$PORT" >/dev/null
  measure daravel-bench-before-run "daravel-${BEFORE#v}" "$1" "$1 workers"
}

# The servers, one after the other, each a line of its own here so that their
# order can turn: a machine that grows warm, or a neighbour that wakes up,
# then does not always meet the same one.
run_daravel() { # engine
  local name=daravel
  [ "$1" = io ] || name="daravel-$1"
  daravel "$1" "$WORKER_COUNTS" "$SCENARIOS" "$name"
}
run_before() {
  echo "== Daravel $BEFORE"
  local workers
  for workers in ${WORKER_COUNTS//,/ }; do
    before "$workers"
  done
}
run_laravel() { # octane or classic
  local workers
  if [ "$1" = octane ]; then
    echo "== Laravel Octane (FrankenPHP worker mode)"
    for workers in ${WORKER_COUNTS//,/ }; do
      laravel laravel-octane octane "$workers"
    done
  else
    echo "== Laravel classic (FrankenPHP, no worker mode)"
    laravel laravel-classic classic "$WORKERS"
  fi
}
run_contender() { # name
  echo "== $1"
  local workers
  for workers in ${WORKER_COUNTS//,/ }; do
    contender "$1" "$workers"
  done
}

servers=()
for engine in ${ENGINES//,/ }; do servers+=("run_daravel $engine"); done
[ -z "$BEFORE" ] || servers+=("run_before")
servers+=("run_laravel octane" "run_laravel classic")
for contender in ${CONTENDERS//,/ }; do servers+=("run_contender $contender"); done

if [ -n "$KEEP_BUILD" ]; then
  seed --skip-build
else
  dart_run "dart pub get >/dev/null"
  seed
fi
mkdir -p "$WORK/data/control"
if [ -n "$CONTROL" ]; then
  daravel io "$WORKERS" 1,2 control/first
fi
for ((i = 0; i < ${#servers[@]}; i++)); do
  seed --skip-build
  # Two words, a function and its argument.
  ${servers[(i + ROTATE) % ${#servers[@]}]}
done
if [ -n "$CONTROL" ]; then
  seed --skip-build
  daravel io "$WORKERS" 1,2 control/last
fi

dart_run "dart run bin/laravel_report.dart /data" | tee "$WORK/data/report.md"
echo "Results: $WORK/data"
