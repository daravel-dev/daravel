#!/usr/bin/env bash
# ci2.sh <engine> <us of work> <rounds> "<factors>": storms against one worker on CPU 0, the variants of the prototype in turns.
set -euo pipefail
engine=$1 us=$2 rounds=$3 factors=$4 port=18471
dart pub get > /dev/null
(cd bench && dart build cli -t zz_badai/server.dart -o /tmp/s | tail -1)
dart compile exe bench/zz_badai/clients.dart -o /tmp/storm | tail -1
ulimit -n 65536 2> /dev/null || ulimit -n "$(ulimit -Hn)"
nproc; grep -m1 "model name" /proc/cpuinfo; uname -r; cat /proc/sys/net/core/somaxconn
declare -A ways=(
  [A]="ZZ_HOLD=0" [B]="ZZ_HOLD=1" [C]="ZZ_DOOR=1 ZZ_PORTION=0" [D]="ZZ_DOOR=2 ZZ_PORTION=0"
  [H]="ZZ_BEHIND=5000" [I]="ZZ_BEHIND=20000" [J]="ZZ_BEHIND=50000"
  [E]="ZZ_LISTEN=1 ZZ_PORTION=0" [F]="ZZ_LISTEN=1 ZZ_DOOR=2 ZZ_PORTION=0" [G]="ZZ_LISTEN=1 ZZ_DOOR=1 ZZ_PORTION=0" )
for round in $(seq 1 "$rounds"); do for factor in $factors; do for n in ${WAYS:-A B C D E F G}; do
  env ${ways[$n]} APP_ENV=production APP_KEY=base64:MDEyMzQ1Njc4OTAxMjM0NTY3ODkwMTIzNDU2Nzg5MDE= APP_PORT=$port APP_ISOLATES=1 DB_DATABASE=:memory: \
    DARAVEL_ENGINE=$engine HTTP_NATIVE_BACKEND=core LOG_LEVEL=error taskset -c 0 /tmp/s/bundle/bin/server > /tmp/server.log 2>&1 & p=$!
  for i in $(seq 1 100); do (exec 3<>/dev/tcp/127.0.0.1/$port) 2> /dev/null && break; sleep 0.1; done
  kill -0 $p || { cat /tmp/server.log; exit 1; }
  c0=$(awk '{print $14+$15}' /proc/$p/stat)
  r=$(taskset -c 1-3 /tmp/storm $port "$us" $((factor * 1000000 / us)) 6)
  c1=$(awk '{print $14+$15}' /proc/$p/stat)
  m=$(awk '/VmHWM/{print int($2/1024)}' /proc/$p/status)
  echo "$n $engine ${factor}x cpu=$((c1-c0))cs mem=${m}MB $r"
  kill -TERM $p; wait $p 2> /dev/null || true; sleep 1
done; done; done
grep -v INFO /tmp/server.log | tail -5 || true
