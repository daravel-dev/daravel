#!/usr/bin/env bash
# Laravel's Chirper benchmark (laravel.com/blog/laravel-rust-benchmark,
# December 2026) on one machine: Daravel's Chirper (bench/chirper), on
# dart:io (`daravel`) and on the native engine (`daravel-native`, the same
# image with DARAVEL_ENGINE=native), next to Laravel's PHP, Go and Rust
# apps, each measured with the post's k6 script, unmodified, through the
# same gzip proxy.
#
#   WORK=/some/dir bash bench/chirper-run/build.sh      # the images, first
#   WORK=/some/dir OUT=/some/dir/results bash bench/chirper-run/run.sh
#   SMOKE=1 WORK=... OUT=... bash bench/chirper-run/run.sh   # steady, 1 min each
#
# Every run starts a fresh MySQL 8.4 (4 GiB, DB_CPUS), the app (1 core,
# 4 GiB, APP_CPUS) with its migrations (the 10 authors and 200 chirps), a
# fresh Caddy (2 GiB, PROXY_CPUS) and k6 v2.3.0 (K6_MEMORY, 8g; K6_CPUS),
# all on one private Docker network without published ports, and removes
# them after. ROUNDS times (3), every app runs the ramp profile, then every
# app the steady profile. The order is that of APPS, begun one app later in
# every round, so that no app always meets the machine in the same state;
# ROUND_OFFSET=n does the rounds from n+1 on, for rounds on several
# machines. The CPU time and memory of the app, MySQL, the proxy and k6 are
# read from their cgroups every second.
#
# The exit code is 1 when a run failed; the others are done all the same.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
WORK=${WORK:?set WORK (the directory build.sh used)}
OUT=${OUT:?set OUT to the results directory}
APPS=${APPS:-daravel daravel-native laravel-php laravel-go laravel-rust}
ROUNDS=${ROUNDS:-3}
ROUND_OFFSET=${ROUND_OFFSET:-0}
PROFILES=${PROFILES:-ramp steady}
SMOKE=${SMOKE:-0}
APP_CPUS=${APP_CPUS:-8}
DB_CPUS=${DB_CPUS:-9-10}
PROXY_CPUS=${PROXY_CPUS:-11-12}
K6_CPUS=${K6_CPUS:-13-14}
K6_MEMORY=${K6_MEMORY:-8g}
NOFILE=${NOFILE:-65536:524288}
NET=daravel-bench-chirper-net
P=daravel-bench-chirper

# shellcheck source=bench/chirper-run/images.sh
. "$HERE/images.sh"
BASE_URL=http://proxy:8080
# A throwaway key for the run, the same for every app (Laravel's format).
APP_KEY=base64:$(printf 'bench-key-%022d' 1 | base64)

# The settings of the post's README for each app, with the database Cloud
# would inject; nothing else is tuned. Daravel gets its framework defaults,
# and as daravel-native the engine besides. Sets APP_ARGS and APP_IMAGE.
app_env() { # app
  APP_IMAGE=$P-$1:local
  APP_ARGS=(-e APP_ENV=production -e APP_DEBUG=false -e APP_KEY="$APP_KEY"
    -e APP_URL="$BASE_URL")
  case "$1" in
    daravel | daravel-native)
      APP_IMAGE=$P-daravel:local
      APP_ARGS+=(-e DB_CONNECTION=mysql -e DB_HOST=mysql -e DB_PORT=3306 \
        -e DB_DATABASE=chirper -e DB_USERNAME=chirper -e DB_PASSWORD=chirper \
        -e LOG_LEVEL=warning -e APP_PORT=8000)
      if [ "$1" = daravel-native ]; then
        APP_ARGS+=(-e DARAVEL_ENGINE=native)
      fi ;;
    laravel-php)
      APP_ARGS+=(-e DB_CONNECTION=mysql -e DB_HOST=mysql -e DB_PORT=3306 \
        -e DB_DATABASE=chirper -e DB_USERNAME=chirper -e DB_PASSWORD=chirper \
        -e LOG_CHANNEL=stderr -e LOG_LEVEL=warning -e OCTANE_SERVER=frankenphp \
        -e OCTANE_WORKERS=4 -e BENCHMARK_CPU_PROFILE=false) ;;
    laravel-go)
      APP_ARGS+=(-e DB_MAX_CONNECTIONS=40 \
        -e DATABASE_URL=mysql://chirper:chirper@mysql:3306/chirper \
        -e SERVER_HOST=0.0.0.0 -e SERVER_PORT=8000) ;;
    laravel-rust)
      APP_ARGS+=(-e DB_CONNECTION=mysql -e LOG_CHANNEL=stderr \
        -e LOG_LEVEL=warning -e DB_MAX_CONNECTIONS=20 \
        -e DATABASE_URL=mysql://chirper:chirper@mysql:3306/chirper \
        -e SERVER_HOST=0.0.0.0 -e SERVER_PORT=8000) ;;
    *)
      echo "unknown app: $1" >&2
      return 64 ;;
  esac
}

cleanup() {
  docker rm -f "$P-k6" "$P-k6-version" "$P-proxy" "$P-app" "$P-mysql" >/dev/null 2>&1 || true
}
trap 'cleanup; [ -n "${SAMPLER:-}" ] && kill "$SAMPLER" 2>/dev/null || true' EXIT

docker network inspect "$NET" >/dev/null 2>&1 ||
  docker network create --internal "$NET" >/dev/null

cgroup_of() { # container
  local id
  id=$(docker inspect --format '{{.Id}}' "$1")
  for dir in "/sys/fs/cgroup/system.slice/docker-$id.scope" "/sys/fs/cgroup/docker/$id"; do
    [ -r "$dir/cpu.stat" ] && { echo "$dir"; return; }
  done
  echo "no cgroup for $1" >&2
  return 1
}

# Every second: time (ms), CPU time (µs), memory.current, anon and
# inactive_file (bytes) of each named container's cgroup, one file each.
sampler() { # dir name=cgroup...
  local dir=$1
  shift
  local spec name cg
  for spec in "$@"; do
    echo "ms,usage_usec,memory_current,anon,inactive_file" > "$dir/stats-${spec%%=*}.csv"
  done
  while :; do
    for spec in "$@"; do
      name=${spec%%=*}
      cg=${spec#*=}
      [ -r "$cg/cpu.stat" ] || continue
      printf '%s,%s,%s,%s,%s\n' "$(date +%s%3N)" \
        "$(awk '$1=="usage_usec"{print $2}' "$cg/cpu.stat")" \
        "$(cat "$cg/memory.current")" \
        "$(awk '$1=="anon"{print $2}' "$cg/memory.stat")" \
        "$(awk '$1=="inactive_file"{print $2}' "$cg/memory.stat")" \
        >> "$dir/stats-$name.csv" 2>/dev/null || true
    done
    sleep 1
  done
}

wait_for() { # description command...
  local what=$1
  shift
  for _ in $(seq 1 240); do
    "$@" >/dev/null 2>&1 && return 0
    sleep 0.5
  done
  echo "timed out waiting for $what" >&2
  return 1
}

# Which engine a Daravel container serves with, from the libraries its
# server has loaded: where the native one cannot run, the server says so in
# its log and serves with dart:io, and its numbers would then stand under
# the wrong name.
engine_of() { # app
  local libraries
  libraries=$(docker exec "$P-app" cat /proc/1/maps |
    grep -oE 'lib(daravel|relic)_native[^/ ]*\.so' | sort -u | tr '\n' ' ') || true
  if [ "$1" = daravel-native ] && [ -z "$libraries" ]; then
    echo "daravel-native serves without the native engine" >&2
    docker logs --tail 60 "$P-app" >&2 || true
    return 1
  fi
  echo "${libraries:-dart:io}"
}

run_one() { # app profile dir
  local app=$1 profile=$2 dir=$3
  # Every step must succeed (set -e does not apply under `||`).
  rm -rf "$dir"
  mkdir -p "$dir"
  cleanup
  echo "== $(date -u +%H:%M:%S) $app $profile -> $dir"

  docker run -d --name "$P-mysql" --network "$NET" --network-alias mysql \
    --cpuset-cpus="$DB_CPUS" --memory=4g --ulimit nofile="$NOFILE" \
    -e MYSQL_ROOT_PASSWORD=chirper-root -e MYSQL_DATABASE=chirper \
    -e MYSQL_USER=chirper -e MYSQL_PASSWORD=chirper "$MYSQL_IMAGE" >/dev/null || return 1
  # The entrypoint's temporary server has no TCP: this answers only once
  # the real one is up.
  wait_for "MySQL" docker exec "$P-mysql" mysqladmin ping --protocol=tcp \
    -h 127.0.0.1 -uchirper -pchirper --silent || return 1

  app_env "$app" || return 1
  docker run -d --name "$P-app" --network "$NET" --network-alias app \
    --cpuset-cpus="$APP_CPUS" --memory=4g --ulimit nofile="$NOFILE" \
    "${APP_ARGS[@]}" "$APP_IMAGE" >/dev/null || return 1
  docker run -d --name "$P-proxy" --network "$NET" --network-alias proxy \
    --cpuset-cpus="$PROXY_CPUS" --memory=2g --ulimit nofile="$NOFILE" \
    -v "$HERE/Caddyfile:/etc/caddy/Caddyfile:ro" "$CADDY_IMAGE" >/dev/null || return 1
  # Through the proxy, with its host: Laravel Rust in production answers
  # only requests for APP_URL's host (400 otherwise).
  if ! wait_for "$app /up" docker exec "$P-proxy" wget -q -O /dev/null "$BASE_URL/up"; then
    docker logs --tail 60 "$P-app" >&2 || true
    return 1
  fi

  case "$app" in
    daravel*) engine_of "$app" > "$dir/engine.txt" || return 1 ;;
  esac

  docker exec "$P-mysql" mysql -uchirper -pchirper -N chirper \
    -e 'SELECT COUNT(*) FROM authors; SELECT COUNT(*) FROM chirps;' \
    > "$dir/dataset.txt" 2>/dev/null || return 1
  # What the edge answers (the k6 preflight checks the same).
  docker exec "$P-proxy" wget -S -q -O /dev/null --header 'Accept: application/json' \
    --header 'Accept-Encoding: gzip' "$BASE_URL/api/v1/chirps" > "$dir/feed-headers.txt" 2>&1 || true

  cp "$WORK/upstream/k6/benchmark.js" "$dir/benchmark.js"
  printf '{}\n' > "$dir/k6-config.json"
  docker run --rm --name "$P-k6-version" --network none "$K6_IMAGE" version > "$dir/k6-version.txt" || return 1

  local mysql_cg app_cg proxy_cg
  app_cg=$(cgroup_of "$P-app") || return 1
  mysql_cg=$(cgroup_of "$P-mysql") || return 1
  proxy_cg=$(cgroup_of "$P-proxy") || return 1
  # The flags of the upstream k6/run.sh, with BASE_URL on the private
  # network. ramp and steady are the script's own profiles.
  date -u +%Y-%m-%dT%H:%M:%S.%3NZ > "$dir/start-utc.txt"
  docker run -d --name "$P-k6" --network "$NET" --cpuset-cpus="$K6_CPUS" \
    --memory="$K6_MEMORY" --ulimit nofile=65536:65536 --user 0 -v "$dir:/out" \
    -e K6_WEB_DASHBOARD=true -e K6_WEB_DASHBOARD_PORT=-1 \
    -e K6_WEB_DASHBOARD_PERIOD=1s -e K6_WEB_DASHBOARD_EXPORT=/out/report.html \
    "$K6_IMAGE" run --config /out/k6-config.json --include-system-env-vars=false \
    --quiet --no-color --log-output none --summary-mode full \
    --summary-trend-stats 'avg,min,med,max,p(50),p(90),p(95),p(99),p(99.9)' \
    --out json=/out/samples.json.gz \
    --env "BASE_URL=$BASE_URL" --env "PROFILE=$profile" /out/benchmark.js >/dev/null || return 1
  sampler "$dir" "app=$app_cg" "mysql=$mysql_cg" "proxy=$proxy_cg" "k6=$(cgroup_of "$P-k6")" &
  SAMPLER=$!
  if [ "$SMOKE" = 1 ]; then
    # The smoke run: the steady profile, stopped after a minute (k6 still
    # writes its summary).
    sleep 60
    docker kill --signal=INT "$P-k6" >/dev/null 2>&1 || true
  fi
  local status
  status=$(docker wait "$P-k6")
  date -u +%Y-%m-%dT%H:%M:%S.%3NZ > "$dir/end-utc.txt"
  kill "$SAMPLER" 2>/dev/null || true
  wait "$SAMPLER" 2>/dev/null || true
  SAMPLER=
  docker logs "$P-k6" > "$dir/summary.txt" 2> "$dir/k6-stderr.txt" || true
  echo "$status" > "$dir/k6-exit.txt"
  docker logs --tail 200 "$P-app" > "$dir/app.log" 2>&1 || true
  docker inspect --format '{{.State.OOMKilled}} {{.RestartCount}} {{.State.Running}}' "$P-app" > "$dir/app-state.txt"
  cleanup
  echo "   k6 exit $status"
}

mkdir -p "$OUT"
# docker takes only an absolute path for a volume.
OUT=$(cd "$OUT" && pwd)
failed=0
if [ "$SMOKE" = 1 ]; then
  for app in $APPS; do
    run_one "$app" steady "$OUT/smoke/$app" || {
      echo "   $app: smoke run failed" >&2
      failed=1
    }
  done
  exit "$failed"
fi
read -ra apps <<< "$APPS"
for ((round = ROUND_OFFSET + 1; round <= ROUND_OFFSET + ROUNDS; round++)); do
  for profile in $PROFILES; do
    for ((i = 0; i < ${#apps[@]}; i++)); do
      app=${apps[(i + round - 1) % ${#apps[@]}]}
      run_one "$app" "$profile" "$OUT/runs/$round/$profile/$app" || {
        echo "   $app $profile round $round failed" >&2
        failed=1
      }
    done
  done
done
exit "$failed"
