#!/usr/bin/env bash
# ci3.sh <engine> <sqlite|pgsql> <rounds> <commit before> <commit of the harness> [<scenarios>]: the benchmark harness on the state before and after, in turns; one
# worker on CPU 0, the clients on 1-3.
set -euo pipefail
engine=$1 db=$2 rounds=$3 before=$4 harness=$5 root=$PWD
git worktree add -q --detach /tmp/before "$before"
for d in "$root" /tmp/before; do (cd "$d" && git checkout -q "$harness" -- bench && dart pub get > /dev/null); done
args="--engine=$engine --server-cpus=0 --isolates=1 --duration=5 --client-isolates=3"
if [ "$db" = pgsql ]; then args="$args --db-url=postgres://bench:bench@127.0.0.1:5432/bench?pool=10 --scenarios=${6:-2,3,4,11,12}"; else args="$args --scenarios=${6:-1,2,3,4,11,12}"; fi
ulimit -n 65536 2> /dev/null || ulimit -n "$(ulimit -Hn)"
nproc; uname -m -r; lscpu | grep -E "Model name|L1i|L2|L3|MHz" || true; skip=
for round in $(seq 1 "$rounds"); do for n in before after; do
  d=$root; [ $n = before ] && d=/tmp/before
  (cd "$d/bench" && taskset -c 1-3 dart run bin/bench.dart $args $skip --out="/tmp/r-$n-$round.json" > "/tmp/r-$n-$round.log" 2>&1) || { tail -40 "/tmp/r-$n-$round.log"; exit 1; }
  jq -r --arg n "$n" --arg r "$round" '.results[] | select(.scenario | startswith("0-") | not) | ["=", $n, $r, .scenario, .connections, .rps, .p50_us, .p99_us, .errors, (.shed // 0), (.server_cores // 0), (.offered_rps // 0)] | join(" ")' "/tmp/r-$n-$round.json"
done; skip=--skip-build; done
