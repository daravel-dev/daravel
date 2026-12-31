#!/usr/bin/env bash
# ci11.sh <engine> <sqlite|pgsql> <rounds> <commit of the harness> <scenarios> "<connections> ..." "<name>=<commit> ...": the benchmark harness on several states
# in turns; one worker on CPU 0, the clients on 1-3. Lines as those of ci9.sh.
set -euo pipefail
engine=$1 db=$2 rounds=$3 harness=$4 scenarios=$5 many=$6 states=$7
args="--engine=$engine --server-cpus=0 --isolates=1 --duration=5 --client-isolates=3 --scenarios=$scenarios"
[ "$db" = sqlite ] || args="$args --db-url=postgres://bench:bench@127.0.0.1:5432/bench?pool=10"
ulimit -n 65536 2> /dev/null || ulimit -n "$(ulimit -Hn)"
nproc; uname -m -r; lscpu | grep -E "Model name|L1i|L2|L3|MHz" || true
for s in $states; do
  git worktree add -q --detach "/tmp/w-${s%%=*}" "${s#*=}"
  (cd "/tmp/w-${s%%=*}" && git checkout -q "$harness" -- bench && dart pub get > /dev/null)
done
declare -A built=()
for round in $(seq 1 "$rounds"); do for connections in $many; do for s in $states; do n=${s%%=*}
  (cd "/tmp/w-$n/bench" && taskset -c 1-3 dart run bin/bench.dart $args --overload-connections="$connections" ${built[$n]:-} --out="/tmp/r-$n-$round.json" > "/tmp/r-$n-$round.log" 2>&1) || { echo "FAILED $n $round"; tail -40 "/tmp/r-$n-$round.log"; continue; }
  built[$n]=--skip-build
  jq -r --arg n "$n" --arg r "$round" '.results[] | select(.scenario | startswith("0-") | not) | ["=", $n, $r, .scenario, .connections, .rps, .p50_us, .p99_us, .errors, (.shed // 0), (.server_cores // 0), (.offered_rps // 0)] | join(" ")' "/tmp/r-$n-$round.json"
done; done; done
