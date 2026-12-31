#!/usr/bin/env bash
# ci8.sh <engine> <us of work> <rounds> "<factors>" <commit before> "<ways>": storms against one worker on CPU 0, in several ways in
# turns: B the state before, N without the door of the loop's line, D with it, R<n> with it and refusals for <n> % of the time.
set -euo pipefail
engine=$1 us=$2 rounds=$3 factors=$4 before=$5 ways=$6 port=18471
git worktree add -q --detach /tmp/before "$before"
cp -r bench/zz_badai /tmp/before/bench/
dart pub get > /dev/null && (cd /tmp/before && dart pub get > /dev/null)
(cd bench && dart build cli -t zz_badai/server.dart -o /tmp/s-after | tail -1)
(cd /tmp/before/bench && dart build cli -t zz_badai/server.dart -o /tmp/s-before | tail -1)
dart compile exe bench/zz_badai/clients.dart -o /tmp/storm | tail -1
ulimit -n 65536 2> /dev/null || ulimit -n "$(ulimit -Hn)"
nproc; grep -m1 "model name" /proc/cpuinfo; uname -r; cat /proc/sys/net/core/somaxconn
for round in $(seq 1 "$rounds"); do for factor in $factors; do for n in $ways; do
  program=after door=1 share=0
  case $n in B) program=before ;; N) door=0 ;; R*) share=${n#R} ;; esac
  env ZZ_DOOR=$door ZZ_SHARE=$share APP_ENV=production APP_KEY=base64:MDEyMzQ1Njc4OTAxMjM0NTY3ODkwMTIzNDU2Nzg5MDE= APP_PORT=$port APP_ISOLATES=1 DB_DATABASE=:memory: \
    DARAVEL_ENGINE=$engine HTTP_NATIVE_BACKEND=core LOG_LEVEL=error taskset -c 0 "/tmp/s-$program/bundle/bin/server" > /tmp/server.log 2>&1 & p=$!
  for i in $(seq 1 100); do (exec 3<>/dev/tcp/127.0.0.1/$port) 2> /dev/null && break; sleep 0.1; done
  kill -0 $p || { cat /tmp/server.log; exit 1; }
  c0=$(awk '{print $14+$15}' /proc/$p/stat)
  r=$(taskset -c 1-3 /tmp/storm $port "$us" "$(awk "BEGIN{print int($factor * 1000000 / $us)}")" 6)
  c1=$(awk '{print $14+$15}' /proc/$p/stat)
  m=$(awk '/VmHWM/{print int($2/1024)}' /proc/$p/status)
  echo "$n $engine ${factor}x cpu=$((c1-c0))cs mem=${m}MB $r"
  kill -TERM $p; wait $p 2> /dev/null || true; sleep 1
done; done; done
