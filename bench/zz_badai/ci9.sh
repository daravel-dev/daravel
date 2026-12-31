#!/usr/bin/env bash
# ci9.sh <engine> <sqlite|pgsql> <rounds> <commit before> <commit of the harness> <scenarios> "<connections> ..." "<ways>": the benchmark harness in
# several ways in turns; one worker on CPU 0, the clients on 1-3. A way: letters and numbers joined by "+", first what serves: B the state before, N without the
# door of the loop's line, D with it, G<n> with it and refusals for at least <n> % of the time, more while those here become more. Then, if asked for: S<n> a
# semi space of <n> MB, H<n> a handful of <n> at most, W those in line as raw bytes.
set -euo pipefail
engine=$1 db=$2 rounds=$3 before=$4 harness=$5 scenarios=$6 many=$7 ways=$8 root=$PWD
git worktree add -q --detach /tmp/before "$before"
for d in "$root" /tmp/before; do (cd "$d" && git checkout -q "$harness" -- bench && dart pub get > /dev/null); done
args="--engine=$engine --server-cpus=0 --isolates=1 --duration=5 --client-isolates=3 --scenarios=$scenarios"
[ "$db" = sqlite ] || args="$args --db-url=postgres://bench:bench@127.0.0.1:5432/bench?pool=10"
ulimit -n 65536 2> /dev/null || ulimit -n "$(ulimit -Hn)"
nproc; uname -m -r; lscpu | grep -E "Model name|L1i|L2|L3|MHz" || true
declare -A built=()
for round in $(seq 1 "$rounds"); do for connections in $many; do for n in $ways; do
  d=$root vars="ZZ_DOOR=1 ZZ_SHARE=0"
  for part in ${n//+/ }; do case $part in
    B) d=/tmp/before ;; D) ;; N) vars="ZZ_DOOR=0 ZZ_SHARE=0" ;; G*) vars="ZZ_DOOR=1 ZZ_GROW=1 ZZ_SHARE=${part#G}" ;;
    S*) vars="$vars DART_VM_OPTIONS=--new_gen_semi_max_size=${part#S}" ;; H*) vars="$vars ZZ_HANDFUL=${part#H}" ;; W) vars="$vars ZZ_RAW=1" ;;
    *) echo "unknown way $n"; exit 1 ;; esac; done
  (cd "$d/bench" && env $vars taskset -c 1-3 dart run bin/bench.dart $args --overload-connections="$connections" ${built[$d]:-} --out="/tmp/r-$n-$round.json" > "/tmp/r-$n-$round.log" 2>&1) || { echo "FAILED $n $round"; tail -40 "/tmp/r-$n-$round.log"; continue; }
  built[$d]=--skip-build
  jq -r --arg n "$n" --arg r "$round" '.results[] | select(.scenario | startswith("0-") | not) | ["=", $n, $r, .scenario, .connections, .rps, .p50_us, .p99_us, .errors, (.shed // 0), (.server_cores // 0), (.offered_rps // 0)] | join(" ")' "/tmp/r-$n-$round.json"
done; done; done
