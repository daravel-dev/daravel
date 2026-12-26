#!/usr/bin/env bash
# storm.sh [options]: builds the application as in production, starts it with a
# database and Redis in a network of their own, and runs the scenes of
# README.md. Exit code 1 when a promise does not hold.
set -euo pipefail
usage() { cat <<'TXT'
storm.sh [options]
  --engine native,io      which HTTP engines, one after another (native,io)
  --scenes 1,3,4,2,5      which scenes; scene 6 is checked after each (1,3,4,2)
                          7, 8, 9 repeat an event of scene 4 and only note what was
                          lost: 7 the handover, 8 a stop, 9 the swap behind the proxy
  --db pgsql|mysql        the database (pgsql)
  --server-cpus LIST      cores of the server; one HTTP isolate for each (0,1)
  --db-cpus LIST          cores of the database and Redis (2)
  --load-cpus LIST        core of the load generator, best one of its own (3)
  --rate N                skips the capacity test: N good answers a second is what the server can do
  --storms 1,2,5,10       scene 1: how many times what the server can do arrives
  --faults LIST           scene 3: of db-stopped,db-frozen,redis-stopped,redis-frozen,db-slow (all)
  --idle N                scene 2: open connections, half of them WebSockets on dart:io (10000)
  --slow N                scene 2: slow readers, and as many slow senders (200)
  --soak-minutes N        length of scene 5 (30)
  --server-env "A=b C=d"  more settings of the server
  --prefix NAME           names of the containers: NAME-net, NAME-db ... (storm)
  --work DIR              build, logs and results (bench/storm/build/work)
  --pub-cache DIR         package cache to use (WORK/pub-cache)
  --skip-build            the application is built already in --work
  --keep                  leaves the containers running
Limits of the promises: --accepted-p99-ms 2000 --refused-p99-ms 1000 --memory-mb 1024
TXT
}
HERE=$(cd "$(dirname "$0")" && pwd); REPO=$(cd "$HERE/../.." && pwd)
engines=native,io scenes=1,3,4,2 db=pgsql server_cpus=0,1 db_cpus=2 load_cpus=3 rate= storms=1,2,5,10 faults=db-stopped,db-frozen,redis-stopped,redis-frozen,db-slow idle=10000 slow=200 soak=30 prefix=storm
work=$HERE/build/work cache='' skip='' keep='' env='' accepted=2000 refused=1000 memory=1024
while [ $# -gt 0 ]; do
  case "$1" in
    --engine) engines=$2 ;; --scenes) scenes=$2 ;; --db) db=$2 ;; --server-cpus) server_cpus=$2 ;; --db-cpus) db_cpus=$2 ;;
    --load-cpus) load_cpus=$2 ;; --rate) rate=$2 ;; --storms) storms=$2 ;; --faults) faults=$2 ;; --idle) idle=$2 ;; --slow) slow=$2 ;; --soak-minutes) soak=$2 ;; --server-env) env=$2 ;; --prefix) prefix=$2 ;;
    --work) work=$2 ;; --pub-cache) cache=$2 ;; --accepted-p99-ms) accepted=$2 ;; --refused-p99-ms) refused=$2 ;; --memory-mb) memory=$2 ;;
    --skip-build) skip=1; shift; continue ;; --keep) keep=1; shift; continue ;; -h|--help) usage; exit 0 ;;
    *) echo "storm: unknown option $1" >&2; usage >&2; exit 64 ;;
  esac
  shift 2
done
case $db in pgsql|mysql) ;; *) echo "storm: --db is pgsql or mysql" >&2; exit 64 ;; esac
mkdir -p "$work"/ctl "$work"/results; work=$(cd "$work" && pwd); cache=${cache:-$work/pub-cache}; mkdir -p "$cache"
# On every container started here, and only those that have it are removed.
label=dev.daravel.storm=$prefix
image=daravel-storm-runner cpus=$server_cpus,$db_cpus,$load_cpus

docker image inspect $image >/dev/null 2>&1 || docker build -q -t $image "$HERE" >/dev/null
if [ -z "$skip" ]; then
  rm -rf "$work/src"; mkdir -p "$work/src/bench/storm"
  tar -C "$REPO" --exclude .dart_tool --exclude build -c packages | tar -x -C "$work/src"
  tar -C "$HERE" --exclude .dart_tool --exclude build -c app | tar -x -C "$work/src/bench/storm"
  docker run --rm --label "$label" --name "$prefix-build" --cpuset-cpus="$cpus" -m 6g -v "$work:/work" -v "$cache:/pub-cache" -v "$HERE:/kit:ro" \
    -e PUB_CACHE=/pub-cache -e HOME=/work/home $image bash -o pipefail -ec '
      gcc -O2 -Wall -o /work/storm /kit/storm.c
      cd /work/src/bench/storm/app && dart pub get | tail -1 && dart build cli -t bin/server.dart -o /work/server | tail -1'
fi

down() {
  local ours
  docker logs "$(docker ps -aqf "label=$label" -f "name=^/$prefix-proxy\$")" > "$work/results/haproxy.log" 2>&1 || true
  ours=$(docker ps -aqf "label=$label")
  # shellcheck disable=SC2086 # one word for each
  [ -z "$ours" ] || docker rm -fv $ours >/dev/null 2>&1 || true
}
[ -n "$keep" ] || trap down EXIT
down; rm -f "$work"/ctl/*
# No network but its own loopback: no connection of the storm reaches the
# machine, its firewall or its connection table.
docker run -d --label "$label" --name "$prefix-net" --network none --cpuset-cpus="$cpus" -m 64m --ulimit core=0 \
  --sysctl net.ipv4.ip_local_port_range="10240 65535" $image sleep infinity >/dev/null
in_net="--network container:$prefix-net --ulimit nofile=65536:65536 --ulimit core=0"
if [ "$db" = pgsql ]; then
  docker run -d --label "$label" --name "$prefix-db" $in_net --cpuset-cpus="$db_cpus" -m 2g --shm-size=512m \
    -e POSTGRES_PASSWORD=secret -e POSTGRES_DB=storm postgres:16 -c max_connections=200 >/dev/null
else
  docker run -d --label "$label" --name "$prefix-db" $in_net --cpuset-cpus="$db_cpus" -m 2g -e MYSQL_ROOT_PASSWORD=secret -e MYSQL_DATABASE=storm \
    mysql:8.4 --max-connections=200 --innodb-use-native-aio=0 >/dev/null
fi
docker run -d --label "$label" --name "$prefix-redis" $in_net --cpuset-cpus="$db_cpus" -m 512m redis:7 >/dev/null
docker run -d --label "$label" --name "$prefix-run" $in_net --cpuset-cpus="$cpus" -m 6g -v "$work:/work" -v "$HERE:/kit:ro" -w /work $image sleep infinity >/dev/null
case ,$scenes, in *,4,*|*,9,*)
  docker run -d --label "$label" --name "$prefix-proxy" $in_net --cpuset-cpus="$db_cpus" -m 512m -v "$HERE/haproxy.cfg:/usr/local/etc/haproxy/haproxy.cfg:ro" haproxy:3.2-alpine >/dev/null ;;
esac
sql() {
  if [ "$db" = pgsql ]; then docker exec -i "$prefix-db" psql -h 127.0.0.1 -U postgres -At -F ' ' storm -c "$1"
  else docker exec -i "$prefix-db" mysql -h 127.0.0.1 -uroot -psecret --protocol=tcp -N -B storm -e "$1" 2>/dev/null | tr '\t' ' '; fi
}
ready=; for _ in $(seq 120); do sql 'select 1' >/dev/null 2>&1 && ready=1 && break; sleep 1; done
[ -n "$ready" ] || { echo "storm: the database did not start" >&2; exit 2; }

docker exec "$prefix-run" python3 -I /kit/driver.py --engines "$engines" --scenes "$scenes" --db "$db" --server-cpus "$server_cpus" \
  --load-cpus "$load_cpus" --rate "${rate:-0}" --storms "$storms" --faults "$faults" --idle "$idle" --slow "$slow" --soak-minutes "$soak" --server-env "$env" \
  --accepted-p99-ms "$accepted" --refused-p99-ms "$refused" --memory-mb "$memory" & driver=$!
# The driver has no access to Docker: it asks here for the few things the
# scenes need of the two servers, by name.
while kill -0 $driver 2>/dev/null; do
  for f in "$work"/ctl/*.req; do
    [ -e "$f" ] || continue
    read -r verb what < "$f" || true; out=${f%.req}.out
    case "$verb $what" in
      "stop db"|"stop redis") docker stop -t 30 "$prefix-$what" ;;
      "start db"|"start redis"|"pause db"|"pause redis"|"unpause db"|"unpause redis") docker "$verb" "$prefix-$what" ;;
      "rows entries"|"rows job_runs") sql "select k, count(*) from $what group by k" ;;
      "count jobs") sql 'select count(*) from jobs' ;;
      "count connections") if [ "$db" = pgsql ]; then sql "select count(*) from pg_stat_activity where backend_type = 'client backend' and pid <> pg_backend_pid()"
        else sql "select count(*) - 1 from information_schema.processlist where user = 'root'"; fi ;;
      *) echo "unknown request" ;;
    esac > "$out.part" 2>&1 || echo "failed" >> "$out.part"
    rm -f "$f"; mv "$out.part" "$out"
  done
  sleep 0.05
done
code=0; wait $driver || code=$?
exit $code
