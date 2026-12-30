#!/usr/bin/env bash
# The public benchmark: Daravel against Laravel on a machine that does
# nothing else, repeated, with a saturation curve and a second load
# generator, and every raw number kept.
#
#   bash bench/public.sh                       # Linux + Docker, well over an hour
#   RUNS=1 DURATION=3 CURVE=16,64 bash bench/public.sh   # a quick dry run
#
# Writes bench/results/<date>-<host>/ (or OUT):
#
#   environment.txt     hardware, kernel, versions, commit, settings
#   runs/<n>/*.json     RUNS × bench/laravel/compare.sh at 64 connections,
#                       each starting with the next server
#   runs/<n>/control/   one server measured first and last in that run
#   pgsql/<n>/*.json    RUNS × the database scenarios (PG_SCENARIOS) on PostgreSQL
#   overload/<n>/*.json RUNS × scenarios 11 and 12 (Daravel under overload,
#                       closed and open loop, with and without load shedding,
#                       on each of ENGINES)
#   curve/*.json        CURVE_SCENARIOS at each of CURVE connections, WORKERS workers
#   oha/*.json          oha against Daravel, Octane and the contenders (GET
#                       scenarios 1, 2, 4)
#   report.md           the tables (bin/public_report.dart)
#   summary.json        the same numbers as JSON
#
# Servers run on SERVER_CPUS and the load generators on CLIENT_CPUS (by
# default WORKERS physical cores, one thread of each, and every thread of
# the other cores), so they never share a core. On a VM, prefer dedicated vCPUs: shared ones measure the
# neighbours. Settings: RUNS (5), DURATION (10 s per scenario), WORKERS (4),
# CURVE (16,64,256,1024), CURVE_SCENARIOS (1,2), DART_IMAGE (dart:stable),
# OHA_VERSION (1.16.0), PG_SCENARIOS (2,3,4,11,12; empty skips PostgreSQL),
# PG_IMAGE (postgres:17), OVERLOAD_CONNECTIONS (512), MAX_IN_FLIGHT (32),
# MAX_QUEUE_DELAY (50, ms), NOFILE (65536:524288, the open-file limit of
# every container), WORK (~/daravel-bench), ENGINES (io,native), BEFORE (a tag
# of this repository, such as v1.27.15, to measure beside the present code).
set -euo pipefail

RUNS=${RUNS:-5}
DURATION=${DURATION:-10}
WORKERS=${WORKERS:-4}
CURVE=${CURVE:-16,64,256,1024}
CURVE_SCENARIOS=${CURVE_SCENARIOS:-1,2}
DART_IMAGE=${DART_IMAGE:-dart:stable}
OHA_VERSION=${OHA_VERSION:-1.16.0}
PG_SCENARIOS=${PG_SCENARIOS-2,3,4,11,12}
PG_IMAGE=${PG_IMAGE:-postgres:17}
NOFILE=${NOFILE:-65536:524288}
export NOFILE
OVERLOAD_CONNECTIONS=${OVERLOAD_CONNECTIONS:-512}
MAX_IN_FLIGHT=${MAX_IN_FLIGHT:-32}
MAX_QUEUE_DELAY=${MAX_QUEUE_DELAY:-50}
WORK=${WORK:-$HOME/daravel-bench}
REPO=$(cd "$(dirname "$0")/.." && pwd)
CPUS=$(nproc)
# The servers get WORKERS physical cores, one thread of each, so that
# "WORKERS workers" has as many cores as workers whatever a server runs
# outside them (password hashing, a database driver's threads, FrankenPHP
# without worker mode); the load generators get every thread of the other
# cores. CPU numbers alone do not say which two are one core, so the cores
# are read from lscpu.
CORE_SPLIT=$(lscpu -p=CPU,CORE,SOCKET | awk -F, -v workers="$WORKERS" '
  /^#/ { next }
  { key = $3 ":" $2
    if (!(key in core)) { core[key] = ++cores; first[cores] = $1 }
    list[core[key]] = list[core[key]] (list[core[key]] == "" ? "" : ",") $1 }
  END {
    for (i = 1; i <= cores; i++) {
      if (i <= workers) { s = s (s == "" ? "" : ",") first[i] }
      else { c = c (c == "" ? "" : ",") list[i] }
    }
    print s " " c
  }')
# One list without the other would be completed from the split above, which
# knows nothing of the list given: the two could then share CPUs.
if { [ -n "${SERVER_CPUS:-}" ] && [ -z "${CLIENT_CPUS:-}" ]; } ||
  { [ -z "${SERVER_CPUS:-}" ] && [ -n "${CLIENT_CPUS:-}" ]; }; then
  echo "public.sh: set SERVER_CPUS and CLIENT_CPUS together, or neither." >&2
  exit 1
fi
SERVER_CPUS=${SERVER_CPUS:-${CORE_SPLIT% *}}
CLIENT_CPUS=${CLIENT_CPUS:-${CORE_SPLIT#* }}
# LARAVEL_BASE_ENV, for the Octane container of the oha step.
# shellcheck source=bench/laravel/env.sh
. "$REPO/bench/laravel/env.sh"
CONTENDERS=${CONTENDERS-laravel-go,laravel-rust}
ENGINES=${ENGINES:-io,native}
BEFORE=${BEFORE:-}
OUT=${OUT:-$REPO/bench/results/$(date -u +%Y-%m-%d)-$(hostname -s)}
PORT=18600

if [ -z "$SERVER_CPUS" ] || [ -z "$CLIENT_CPUS" ]; then
  echo "public.sh needs more physical cores than WORKERS ($WORKERS), so that the load generators" \
    "have cores of their own; this machine has $CPUS CPUs (count its physical cores with lscpu)." \
    "Set WORKERS lower, or SERVER_CPUS and CLIENT_CPUS." >&2
  exit 1
fi
if [ -e "$OUT" ]; then
  echo "$OUT exists; remove it or set OUT." >&2
  exit 1
fi
mkdir -p "$OUT/runs" "$OUT/pgsql" "$OUT/overload" "$OUT/curve" "$OUT/oha" "$WORK/tools"
export DURATION WORKERS SERVER_CPUS CLIENT_CPUS WORK DART_IMAGE PG_IMAGE \
  OVERLOAD_CONNECTIONS MAX_IN_FLIGHT MAX_QUEUE_DELAY CONTENDERS ENGINES BEFORE

# --- oha, pinned. The checksum is the one of the release asset on GitHub.
case "$(uname -m)" in
  x86_64) OHA_ASSET=oha-linux-amd64 ;;
  aarch64) OHA_ASSET=oha-linux-arm64 ;;
  *) echo "No oha build for $(uname -m)." >&2; exit 1 ;;
esac
case "$OHA_VERSION $OHA_ASSET" in
  "1.16.0 oha-linux-amd64")
    OHA_SHA256=${OHA_SHA256:-620bb9e16fb53eabc9a3fc45f88bdb41fefa3fee5c05e75892011ce320391716} ;;
  "1.16.0 oha-linux-arm64")
    OHA_SHA256=${OHA_SHA256:-99a790eb8c3e0feaca974bd6b32f0f8d4426a0c5b289f39e833e5b2c7529cd39} ;;
esac
OHA="$WORK/tools/oha-$OHA_VERSION"
if [ ! -x "$OHA" ]; then
  curl -fsSL -o "$OHA.part" \
    "https://github.com/hatoo/oha/releases/download/v$OHA_VERSION/$OHA_ASSET"
  if [ -n "${OHA_SHA256:-}" ]; then
    echo "$OHA_SHA256  $OHA.part" | sha256sum -c --quiet -
  else
    echo "warning: no OHA_SHA256 for $OHA_ASSET $OHA_VERSION; not verified." >&2
  fi
  chmod +x "$OHA.part"
  mv "$OHA.part" "$OHA"
fi

# --- What the numbers were measured on.
docker pull -q "$DART_IMAGE" >/dev/null
if [ -n "$PG_SCENARIOS" ]; then docker pull -q "$PG_IMAGE" >/dev/null; fi
docker build --network=host -q -t daravel-bench-laravel "$REPO/bench/laravel" >/dev/null
for contender in ${CONTENDERS//,/ }; do
  docker build --network=host -q -t "daravel-bench-$contender" "$REPO/bench/$contender" >/dev/null
done
{
  echo "date:        $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "commit:      $(git -C "$REPO" rev-parse HEAD 2>/dev/null || echo unknown)$(
    [ -n "$(git -C "$REPO" status --porcelain 2>/dev/null)" ] && echo ' (uncommitted changes)')"
  echo "daravel:     $(sed -n "s/^const String daravelVersion = '\(.*\)';/\1/p" \
    "$REPO/packages/daravel/lib/src/foundation/version.dart")"
  echo "cpu:         $(lscpu | sed -n 's/^Model name: *//p')"
  echo "cores:       $(lscpu -p=CORE,SOCKET | grep -v '^#' | sort -u | wc -l) ($CPUS threads)"
  echo "memory:      $(free -h | awk '/^Mem:/ {print $2}')"
  # systemd-detect-virt prints "none" and exits 1 on bare metal.
  virtualised=$(systemd-detect-virt 2>/dev/null || true)
  echo "virtualised: ${virtualised:-unknown}"
  echo "governor:    $(cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null || echo n/a)"
  echo "kernel:      $(uname -sr)"
  echo "docker:      $(docker version --format '{{.Server.Version}}')"
  echo "dart:        $(docker run --rm "$DART_IMAGE" dart --version 2>&1 | head -1)" \
    "($(docker image inspect --format '{{index .RepoDigests 0}}' "$DART_IMAGE"))"
  docker run --rm --entrypoint sh daravel-bench-laravel -c '
    echo "php:         $(php -r "echo PHP_VERSION;") (opcache.enable=$(php -r "echo ini_get(\"opcache.enable\");"), opcache.jit=$(php -r "echo ini_get(\"opcache.jit\");"))"
    echo "frankenphp:  $(frankenphp version | head -1)"
    echo "laravel:     $(php artisan --version)"
    echo "octane:      $(composer show laravel/octane 2>/dev/null | sed -n "s/^versions *: *[*]* *//p")"'
  # The contenders' versions, from the files that pin them.
  for contender in ${CONTENDERS//,/ }; do
    case "$contender" in
      laravel-go)
        echo "laravel go:  $(sed -n 's/^\(require\)\{0,1\}[[:space:]]*go\.laravel\.com \(v[^ ]*\).*/\2/p' \
          "$REPO/bench/laravel-go/app/go.mod" | head -1)" \
          "($(sed -n 's/^FROM \(golang:[^ @]*\).*/\1/p' "$REPO/bench/laravel-go/Dockerfile"))" ;;
      laravel-rust)
        echo "laravel rust: $(awk -F'"' '$1 == "name = " && $2 == "laravel-rust" {getline; print $2; exit}' \
          "$REPO/bench/laravel-rust/Cargo.lock")" \
          "($(sed -n 's/^FROM \(rust:[^ @]*\).*/\1/p' "$REPO/bench/laravel-rust/Dockerfile"))" ;;
    esac
  done
  if [ -n "$PG_SCENARIOS" ]; then
    echo "postgres:    $(docker run --rm "$PG_IMAGE" postgres --version)" \
      "($(docker image inspect --format '{{index .RepoDigests 0}}' "$PG_IMAGE"))"
  fi
  echo "oha:         $("$OHA" --version) ($OHA_ASSET, sha256 $(sha256sum "$OHA" | cut -c1-16)…)"
  echo "settings:    RUNS=$RUNS DURATION=${DURATION}s WORKERS=$WORKERS CURVE=$CURVE" \
    "CURVE_SCENARIOS=$CURVE_SCENARIOS PG_SCENARIOS=$PG_SCENARIOS" \
    "OVERLOAD_CONNECTIONS=$OVERLOAD_CONNECTIONS MAX_IN_FLIGHT=$MAX_IN_FLIGHT" \
    "MAX_QUEUE_DELAY=${MAX_QUEUE_DELAY}ms NOFILE=$NOFILE ENGINES=$ENGINES BEFORE=${BEFORE:-none}"
  echo "cpus:        servers $SERVER_CPUS, load generators $CLIENT_CPUS"
  echo "load before: $(cut -d' ' -f1-3 /proc/loadavg)"
  echo "containers:  $(docker ps -q | wc -l) running before the run"
} | tee "$OUT/environment.txt"

# --- 1. Repeated runs: the median and spread of every scenario. The first
# one builds what all of them measure.
unset KEEP_BUILD
for run in $(seq 1 "$RUNS"); do
  echo "== Run $run of $RUNS"
  ROTATE=$((run - 1)) CONTROL=1 CONNECTIONS=64 bash "$REPO/bench/laravel/compare.sh"
  export KEEP_BUILD=1
  mkdir -p "$OUT/runs/$run/control"
  cp "$WORK/data"/*.json "$WORK/data/report.md" "$OUT/runs/$run/"
  cp "$WORK/data/control"/*.json "$OUT/runs/$run/control/"
done

# --- 1b. The same on PostgreSQL, for the scenarios that query.
if [ -n "$PG_SCENARIOS" ]; then
  for run in $(seq 1 "$RUNS"); do
    echo "== PostgreSQL run $run of $RUNS"
    ROTATE=$((run - 1)) DB=pgsql SCENARIOS=$PG_SCENARIOS CONNECTIONS=64 \
      bash "$REPO/bench/laravel/compare.sh"
    mkdir -p "$OUT/pgsql/$run"
    cp "$WORK/data"/*.json "$WORK/data/report.md" "$OUT/pgsql/$run/"
  done
fi

# --- 2. The saturation curve, WORKERS workers only.
echo "== Saturation curve ($CURVE connections)"
CONNECTIONS=$CURVE WORKER_COUNTS=$WORKERS SCENARIOS=$CURVE_SCENARIOS \
  bash "$REPO/bench/laravel/compare.sh"
cp "$WORK/data"/*.json "$OUT/curve/"

# --- 3. oha against the same servers. The last compare.sh left the AOT
# build and the seeded database in $WORK.
wait_up() { # container
  for _ in $(seq 1 600); do
    if curl -fs -m 5 -o /dev/null "http://127.0.0.1:$PORT/up"; then return 0; fi
    sleep 0.2
  done
  echo "Nothing answered /up on port $PORT. The log of $1:" >&2
  docker logs --tail 40 "$1" >&2 || true
  return 1
}
oha_all() { # server
  # Same keep-alive connections and duration as the harness, after a warm-up.
  # -w: requests in flight at the deadline finish instead of counting as
  # errors, as the harness does. No compressed answers are asked for, as in
  # the harness.
  for scenario in 1-ping:/ping 2-show-json-query:/api/users/42 4-eager-loading:/api/posts; do
    taskset -c "$CLIENT_CPUS" "$OHA" -z 2s -c 64 -w --disable-compression --no-tui --output-format quiet \
      "http://127.0.0.1:$PORT${scenario#*:}"
    taskset -c "$CLIENT_CPUS" "$OHA" -z "${DURATION}s" -c 64 -w --disable-compression --no-tui --output-format json \
      "http://127.0.0.1:$PORT${scenario#*:}" \
      >"$OUT/oha/$1_w${WORKERS}_c64_${scenario%%:*}.json"
  done
}
stop() { docker rm -f "$1" >/dev/null 2>&1 || true; }
trap 'stop daravel-bench-serve; stop daravel-bench-laravel-run
  for contender in ${CONTENDERS//,/ }; do stop "daravel-bench-$contender-run"; done' EXIT

for engine in ${ENGINES//,/ }; do
  echo "== oha $OHA_VERSION: Daravel, $engine"
  name=daravel
  [ "$engine" = io ] || name="daravel-$engine"
  stop daravel-bench-serve
  docker run -d --name daravel-bench-serve --network host --ulimit nofile="$NOFILE" \
    -v "$WORK/src:/src" -v "$WORK/data:/data" -v "$WORK/pub-cache:/root/.pub-cache" \
    -w /src/bench "$DART_IMAGE" sh -c "exec dart run bin/bench.dart --serve --skip-build \
      --engine=$engine --database=/data/bench.sqlite --server-cpus=$SERVER_CPUS \
      --isolates=$WORKERS --port=$PORT" >/dev/null
  wait_up daravel-bench-serve
  oha_all "$name"
  stop daravel-bench-serve
done

echo "== oha $OHA_VERSION: Laravel Octane"
stop daravel-bench-laravel-run
# The settings compare.sh starts Laravel with: without them (the key
# among them) Octane's workers fail at boot and nothing answers.
docker run -d --name daravel-bench-laravel-run --network host --ulimit nofile="$NOFILE" \
  --cpuset-cpus="$SERVER_CPUS" -v "$WORK/data:/data" "${LARAVEL_BASE_ENV[@]}" \
  -e MODE=octane -e WORKERS="$WORKERS" -e PORT=$PORT daravel-bench-laravel >/dev/null
wait_up daravel-bench-laravel-run
oha_all laravel-octane
stop daravel-bench-laravel-run

for contender in ${CONTENDERS//,/ }; do
  echo "== oha $OHA_VERSION: $contender"
  stop "daravel-bench-$contender-run"
  docker run -d --name "daravel-bench-$contender-run" --network host --ulimit nofile="$NOFILE" \
    --cpuset-cpus="$SERVER_CPUS" -v "$WORK/data:/data" \
    -e WORKERS="$WORKERS" -e PORT=$PORT "daravel-bench-$contender" >/dev/null
  wait_up "daravel-bench-$contender-run"
  oha_all "$contender"
  stop "daravel-bench-$contender-run"
done

# --- 3b. Scenarios 11 and 12: Daravel under overload, without a limit, with
# the limits it sets itself in production, with HTTP_MAX_IN_FLIGHT, and with
# HTTP_MAX_QUEUE_DELAY added: flooded with
# OVERLOAD_CONNECTIONS clients that retry at once (11), and at 1.5 times its
# capacity from clients that do not (12, open loop). Laravel has no
# equivalent to compare. Reuses the AOT build and the seeded SQLite
# database the last compare.sh left in $WORK.
OVERLOAD_WORKERS=1
[ "$WORKERS" = 1 ] || OVERLOAD_WORKERS="1,$WORKERS"
for run in $(seq 1 "$RUNS"); do
  for engine in ${ENGINES//,/ }; do
    echo "== Overload run $run of $RUNS, $engine"
    name=daravel
    [ "$engine" = io ] || name="daravel-$engine"
    docker run --rm --network host --ulimit nofile="$NOFILE" \
      -v "$WORK/src:/src" -v "$WORK/data:/data" -v "$WORK/pub-cache:/root/.pub-cache" \
      -w /src/bench "$DART_IMAGE" sh -c "taskset -c $CLIENT_CPUS dart run bin/bench.dart \
        --skip-build --engine=$engine --database=/data/bench.sqlite --server-cpus=$SERVER_CPUS \
        --isolates=$OVERLOAD_WORKERS --duration=$DURATION --scenarios=11,12 \
        --overload-connections=$OVERLOAD_CONNECTIONS --max-in-flight=$MAX_IN_FLIGHT \
        --max-queue-delay=$MAX_QUEUE_DELAY --out=/data/overload.json"
    mkdir -p "$OUT/overload/$run"
    cp "$WORK/data/overload.json" "$OUT/overload/$run/$name.json"
  done
done

# --- 4. The report.
report() {
  docker run --rm -v "$WORK/src:/src" -v "$WORK/pub-cache:/root/.pub-cache" \
    -v "$OUT:/out:ro" -w /src/bench "$DART_IMAGE" dart run bin/public_report.dart /out "$@"
}
report >"$OUT/report.md"
report --json >"$OUT/summary.json"
cat "$OUT/report.md"
echo "Results: $OUT"
