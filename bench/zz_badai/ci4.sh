#!/usr/bin/env bash
# ci4.sh <engine> <sqlite|pgsql> <rounds> <commit of the harness> <scenarios> "<values of ZZ_BEHIND>": the benchmark harness on one program with several values
# of the threshold, in turns; one worker on CPU 0, the clients on 1-3.
set -euo pipefail
engine=$1 db=$2 rounds=$3 harness=$4 scenarios=$5 values=$6
git checkout -q "$harness" -- bench && dart pub get > /dev/null
args="--engine=$engine --server-cpus=0 --isolates=1 --duration=5 --client-isolates=3 --scenarios=$scenarios"
[ "$db" = sqlite ] || args="$args --db-url=postgres://bench:bench@127.0.0.1:5432/bench?pool=10"
ulimit -n 65536 2> /dev/null || ulimit -n "$(ulimit -Hn)"
nproc; uname -m -r; lscpu | grep -E "Model name|L1i|L2|L3|MHz" || true; skip=
for round in $(seq 1 "$rounds"); do for v in $values; do
  (cd bench && env ZZ_BEHIND="$v" taskset -c 1-3 dart run bin/bench.dart $args $skip --out="/tmp/r-$v-$round.json" > "/tmp/r-$v-$round.log" 2>&1) || { tail -40 "/tmp/r-$v-$round.log"; exit 1; }
  jq -r --arg n "$v" --arg r "$round" '.results[] | select(.scenario | startswith("0-") | not) | ["=", $n, $r, .scenario, .connections, .rps, .p50_us, .p99_us, .errors, (.shed // 0), (.server_cores // 0), (.offered_rps // 0)] | join(" ")' "/tmp/r-$v-$round.json"
  skip=--skip-build
done; done
