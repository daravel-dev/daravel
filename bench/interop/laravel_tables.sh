#!/usr/bin/env bash
# The tables and files that Daravel and a real Laravel 8 to 13 share, worked
# by both (Linux and Docker; network access for Composer):
#
#   bash bench/interop/laravel_tables.sh
#   VERSIONS="13" bash bench/interop/laravel_tables.sh
#
# Laravel makes its tables with its own migrations in one SQLite database;
# then, through artisan and dartisan where there is a command:
#
# A. migrations: each reads the other's rows and leaves its batches alone.
# B. jobs: each runs its own and leaves the other's as they are: waiting,
#    delayed, reserved and past retry_after.
# C. failed_jobs and job_batches: listed, retried and pruned by the other. A
#    retried job is the job that failed, and runs.
# D. cache and cache_locks: a lock of one is refused to the other; a value of
#    Laravel's is no value to Daravel and stays (the guide says so).
# E. notifications, both ways, with read_at.
# F. Signed URLs of a path, both ways, with an end and without.
# G. The down file of a shared storage/framework, both ways.
# H. Models: encrypted, JSON, decimal, enum and date casts, dates of a time
#    zone, and soft deletes.
# I. Cursors of cursorPaginate, both ways.
# J. personal_access_tokens, made by Sanctum's own migration: Daravel migrates
#    beside it, a token of each lets its user in on the other side, and a
#    rollback of Daravel's leaves them.
set -uo pipefail

WORK=${WORK:-$HOME/daravel-bench}
REPO=$(cd "$(dirname "$0")/../.." && pwd)
VERSIONS=${VERSIONS:-8 9 10 11 12 13}
KEY="base64:$(head -c 32 /dev/urandom | base64)"
. "$REPO/bench/interop/laravel_image.sh"

# Created here first: a directory Docker creates for a mount is root's.
mkdir -p "$WORK" || exit 1
docker run --rm -v "$WORK:/w" dart:stable rm -rf /w/src /w/tables >/dev/null
mkdir -p "$WORK/src" "$WORK/pub-cache" "$WORK/tables" || exit 1
tar -C "$REPO" --exclude=.git --exclude=.dart_tool --exclude=build \
  --exclude=node_modules --exclude='docs/reviews' --exclude='docs/external-reviews' -cf - . |
  tar -C "$WORK/src" -xf - || exit 1
timeout 600 docker run --rm --network host -v "$WORK/src:/src" \
  -v "$WORK/pub-cache:/root/.pub-cache" -w /src dart:stable sh -c \
  'dart pub get && cd bench && dart build cli -t bin/laravel_tables.dart -o build/tables' >"$WORK/tables/build.txt" 2>&1 || {
  echo "Could not build bench/bin/laravel_tables.dart"
  tail -5 "$WORK/tables/build.txt"
  exit 1
}

stop() { docker rm -f tables-laravel tables-daravel >/dev/null 2>&1; }
trap stop EXIT
# Each step is a process in a container that stays.
laravel() { docker exec tables-laravel php /harness/laravel_tables.php "$@" 2>&1 | tail -1; }
artisan() { laravel artisan "$@"; }
daravel() { docker exec tables-daravel /src/bench/build/tables/bundle/bin/laravel_tables "$@" 2>&1 | tail -1; }
dartisan() { docker exec tables-daravel /src/bench/build/tables/bundle/bin/laravel_tables dartisan "$@" 2>&1 | tr -s ' \n' ' '; }
rows() { laravel rows "$1"; }
sql() { laravel run "$1" >/dev/null; }
same() { # name before after
  if [ "$2" = "$3" ]; then echo "  PASS $1"; else
    echo "  FAIL $1"
    echo "   before: $2"
    echo "   after:  $3"
    status=1
  fi
}
RAN="select side, n from runs order by id"
JOBS="select id, queue, payload, attempts, reserved_at, available_at from jobs"
LARAVELS="$JOBS where payload like '%CallQueuedHandler%' order by id"

for major in $VERSIONS; do
  image_for "$major" || {
    echo "FAIL Laravel $major: the image did not build"
    status=1
    continue
  }
  shared="$WORK/tables/$major"
  mkdir -p "$shared/daravel/storage/framework"/{views,sessions,cache/data}
  env_for=(-e APP_ENV=local -e APP_DEBUG=false -e "APP_KEY=$KEY" -e APP_URL=http://localhost
    -e DB_CONNECTION=sqlite -e DB_DATABASE=/shared/app.sqlite -e QUEUE_CONNECTION=database
    -e CACHE_STORE=database -e CACHE_DRIVER=database -e CACHE_PREFIX=shared_ -e SESSION_DRIVER=array
    -e "COMPAT_LARAVEL_VERSION=$major")
  stop
  docker run -d --name tables-laravel -v "$shared:/shared" -v "$REPO/bench/interop:/harness:ro" \
    -v "$shared/daravel/storage/framework:/app/storage/framework" -w /app "${env_for[@]}" \
    "daravel-interop-laravel-$major" sleep infinity >/dev/null
  docker run -d --name tables-daravel -v "$shared:/shared" -v "$WORK/src:/src:ro" \
    -w /shared/daravel "${env_for[@]}" dart:stable sleep infinity >/dev/null
  docker exec tables-laravel touch /shared/app.sqlite
  echo "== Laravel $(laravel setup)"

  echo " migrations"
  before=$(rows "select migration, batch from migrations order by id")
  check "Sanctum's migration has made its table" '_create_personal_access_tokens_table","batch":1' "$before"
  check "Daravel migrates beside Laravel's tables" "exit=0" "$(dartisan migrate --force)"
  check "with a batch of its own" '"migration":"2026_01_02_000000_create_pages_table","batch":2' \
    "$(rows "select migration, batch from migrations where migration like '%pages%'")"
  same "Laravel's rows stay" "$before" "$(rows "select migration, batch from migrations where batch = 1 order by id")"
  check "Laravel has nothing to migrate" "exit=0" "$(artisan migrate --force)"
  check "Daravel's status knows its own" "create_pages_table" "$(dartisan migrate:status)"
  sql "insert into cache (key, value, expiration) values ('kept', 'i:1;', 2000000000)"
  sql "insert into notifications (id, type, notifiable_type, notifiable_id, data) values ('kept', 'x', 'y', 1, '[]')"
  sql "insert into failed_jobs (uuid, connection, queue, payload, exception) values ('kept', 'x', 'y', '{}', 'e')"
  artisan migrate:rollback --force >/dev/null
  check "Laravel's rollback leaves Daravel's batch" '"n":5' "$(rows "select count(*) as n from pages")"
  sql "insert into migrations (migration, batch) values ('2030_01_01_000000_create_theirs_table', 9)"
  passed=$(dartisan migrate:rollback --force)
  check "Daravel's rollback passes over one of Laravel's" 'Migration not found: [2030_01_01_000000_create_theirs_table]' "$passed"
  check "without an error" "exit=0" "$passed"
  check "which stays recorded" '"batch":9' "$(rows "select batch from migrations where migration like '%theirs%'")"
  sql "delete from migrations where batch = 9"
  dartisan migrate:rollback --force >/dev/null
  check "Daravel's rollback takes its own table" '[]' "$(rows "select name from sqlite_master where name = 'pages'")"
  check "and none of Laravel's with rows" '"cache":1,"notifications":1,"failed":1' \
    "$(rows "select (select count(*) from cache where key = 'kept') as cache, (select count(*) from notifications) as notifications, (select count(*) from failed_jobs) as failed")"
  check "nor an empty one" '"n":7' \
    "$(rows "select count(*) as n from sqlite_master where name in ('jobs', 'job_batches', 'failed_jobs', 'cache', 'cache_locks', 'notifications', 'personal_access_tokens')")"
  sql "delete from cache"; sql "delete from notifications"; sql "delete from failed_jobs"
  check "and migrates again" "exit=0" "$(dartisan migrate --force)"

  echo " personal_access_tokens"
  said=$(dartisan migrate --force)
  if [[ "$(rows "select sql from sqlite_master where name = 'personal_access_tokens'")" != *expires_at* ]]; then
    check "Daravel names the column that Sanctum 2 did not make" 'without [expires_at]' "$said"
    while read -r statement; do
      sql "$statement"
    done < <(grep -oE 'ALTER TABLE [^;]*|CREATE INDEX [^;)]*\)' <<<"$said")
    said=$(dartisan migrate --force)
    check "What it says adds the index too" 'expires_at' \
      "$(rows "select sql from sqlite_master where type = 'index' and sql like '%(\"expires_at\")%'")"
  fi
  same "Daravel misses no column" "" "$(grep -o 'was made without.*' <<<"$said")"
  theirs=$(field plain <<<"$(laravel token-write)")
  ours=$(field plain <<<"$(daravel token-write)")
  for when in "" " after the rollback"; do
    check "Daravel lets Laravel's token in$when" '"user":7,"can":true,"cannot":false' "$(daravel token-read "$theirs")"
    check "Laravel lets Daravel's token in$when" '"user":7,"can":true,"cannot":false' "$(laravel token-read "$ours")"
    [ -n "$when" ] || check "Daravel rolls back" "exit=0" "$(dartisan migrate:rollback --force)"
  done
  check "which leaves both" '"n":2' "$(rows "select count(*) as n from personal_access_tokens")"
  check "and Laravel has nothing to migrate" "exit=0" "$(artisan migrate --force)"
  check "nor stops Daravel" "exit=0" "$(dartisan migrate --force)"

  echo " jobs"
  laravel push 1 >/dev/null
  laravel push 2 3600 >/dev/null
  laravel push 3 >/dev/null
  sql "update jobs set reserved_at = 1000, attempts = 1 where payload like '%i:3;%'"
  daravel push 11 >/dev/null
  daravel push 12 3600 >/dev/null
  before=$(rows "$LARAVELS")
  dartisan queue:work --stop-when-empty --queue=default >/dev/null
  check "Daravel runs its own job" '[{"side":"daravel","n":11}]' "$(rows "$RAN")"
  same "Laravel's jobs stay: waiting, delayed, past retry_after" "$before" "$(rows "$LARAVELS")"
  before=$(rows "$JOBS where payload not like '%CallQueuedHandler%'")
  artisan queue:work --stop-when-empty --queue=default --tries=3 >/dev/null
  check "Laravel runs its own, the abandoned one too" '{"side":"laravel","n":1},{"side":"laravel","n":3}]' "$(rows "$RAN")"
  same "Daravel's delayed job stays" "$before" "$(rows "$JOBS where payload not like '%CallQueuedHandler%'")"
  sql "delete from jobs"; sql "delete from runs"

  echo " failed_jobs"
  laravel push-failing 4 >/dev/null
  artisan queue:work --stop-when-empty --tries=1 >/dev/null
  failed=$(rows "select uuid, payload from failed_jobs")
  uuid=$(field uuid <<<"$failed")
  check "Daravel lists Laravel's failed job" "$uuid" "$(dartisan queue:failed)"
  check "and pushes it back" "exit=0" "$(dartisan queue:retry "$uuid")"
  same "as it was" "$failed" "$(rows "select '$uuid' as uuid, payload from jobs")"
  sql "insert into runs (side, n) values ('mended', 0)"
  artisan queue:work --stop-when-empty --tries=1 >/dev/null
  check "Laravel runs it" '{"side":"laravel","n":4}' "$(rows "$RAN")"
  sql "delete from runs"
  daravel push-failing 14 >/dev/null
  daravel push-empty >/dev/null
  dartisan queue:work --stop-when-empty --tries=1 >/dev/null
  check "Daravel's failed jobs" '"n":2' "$(rows "select count(*) as n from failed_jobs")"
  check "Laravel lists them" "exit=0" "$(artisan queue:failed)"
  check "and pushes them back" '"n":2' "$(artisan queue:retry all >/dev/null; rows "select count(*) as n from jobs")"
  sql "insert into runs (side, n) values ('mended', 0)"
  dartisan queue:work --stop-when-empty --tries=1 >/dev/null
  check "Daravel runs one with data" '{"side":"daravel","n":14}' "$(rows "$RAN")"
  check "and one without" '{"side":"daravel","n":0}' "$(rows "$RAN")"
  sql "delete from runs"; sql "delete from failed_jobs"; sql "delete from jobs"
  daravel push 15 >/dev/null
  artisan queue:work --stop-when-empty --tries=1 >/dev/null
  check "a job of Daravel's that Laravel took is in failed_jobs" '"n":1' "$(rows "select count(*) as n from failed_jobs")"
  dartisan queue:retry all >/dev/null
  dartisan queue:work --stop-when-empty >/dev/null
  check "and runs once Daravel retries it" '{"side":"daravel","n":15}' "$(rows "$RAN")"
  sql "delete from runs"; sql "delete from failed_jobs"; sql "delete from jobs"

  row="insert into failed_jobs (uuid, connection, queue, payload, exception, failed_at) values"
  now=$(date -u '+%F %T') ago=$(date -u -d '-2 days' '+%F %T')
  sql "$row ('new', 'database', 'default', '{}', 'e', '$now'), ('old', 'database', 'default', '{}', 'e', '$ago')"
  dartisan queue:prune-failed --hours=24 >/dev/null
  check "Daravel prunes the old one only" '[{"uuid":"new"}]' "$(rows "select uuid from failed_jobs")"
  sql "delete from failed_jobs"
  laravel batches >/dev/null
  dartisan queue:prune-batches --hours=24 >/dev/null
  check "Daravel prunes the batch that ended" 'null' "$(laravel batch old)"
  check "and leaves the open one, as Laravel reads it" '"name":"open","totalJobs":1,"pendingJobs":1' "$(laravel batch open)"

  echo " cache and cache_locks"
  taken=$(laravel lock 60)
  check "Laravel takes the lock" '"got":true' "$taken"
  check "Daravel is refused" '"got":false' "$(daravel lock 60)"
  check "and lets it go for its owner" '"released":true' "$(daravel unlock "$(field owner <<<"$taken")")"
  taken=$(daravel lock 60)
  check "Daravel takes the lock" '"got":true' "$taken"
  check "Laravel is refused" '"got":false' "$(laravel lock 60)"
  check "and lets it go for its owner" '"released":true' "$(laravel unlock "$(field owner <<<"$taken")")"
  laravel lock 60 >/dev/null
  sql "update cache_locks set expiration = 1000"
  check "Daravel takes a lock of Laravel's that is over" '"got":true' "$(daravel lock 60)"
  sql "update cache_locks set expiration = 1000"
  check "Laravel takes a lock of Daravel's that is over" '"got":true' "$(laravel lock 60)"
  check "Laravel counts" '"visits":42' "$(laravel cache-put)"
  check "Daravel has no value for it" '"visits":null' "$(daravel cache-get)"
  check "and leaves it" '"visits":42' "$(laravel cache-get)"

  echo " notifications"
  laravel notify >/dev/null
  read=$(daravel notifications read)
  check "Daravel reads Laravel's" '"type":"TablesNotification","data":{"from":"Laravel","n":1.5,"text":"é/"},"read":false' "$read"
  check "and one without data" '"data":{},"read":false' "$read"
  read=$(laravel notifications)
  check "Laravel sees that they are read" '"data":{"from":"Laravel","n":1.5,"text":"é/"},"read":true' "$read"
  daravel notify >/dev/null
  read=$(laravel notifications)
  check "Laravel reads Daravel's" '"type":"TablesNotificationOfDaravel","data":{"from":"Daravel","n":1.5,"text":"é/"},"read":false' "$read"
  check "and one without data" '"type":"TablesNotificationOfDaravel","data":[],"read":false' "$read"

  echo " signed URLs"
  for seconds in 0 600; do
    check "Daravel accepts Laravel's (ends in $seconds s)" '"body":"valid"' "$(daravel request "$(laravel sign $seconds)")"
    check "Laravel accepts Daravel's (ends in $seconds s)" '"body":"valid"' "$(laravel request "$(daravel sign $seconds)")"
  done
  check "Daravel refuses Laravel's that is over" '"body":"invalid"' "$(daravel request "$(laravel sign -5)")"
  check "Laravel refuses Daravel's that is over" '"body":"invalid"' "$(laravel request "$(daravel sign -5)")"
  check "Daravel refuses one that was changed" '"body":"invalid"' "$(daravel request "$(laravel sign 600)&x=1")"

  echo " maintenance mode"
  artisan down --secret=rahasia --retry=60 --refresh=15 --status=503 >/dev/null
  down=$(daravel request /open)
  check "Daravel is down with Laravel" '"status":503,"retry":"60","refresh":"15"' "$down"
  cookie=$(sed -E 's/.*"cookies":"([^"]*)".*/\1/' <<<"$(daravel request /rahasia)")
  check "Laravel's secret opens Daravel" '"body":"open"' "$(daravel request /open "$cookie")"
  check "and a page that Laravel leaves open is open" '"body":"free"' "$(daravel request /free/1)"
  artisan up >/dev/null
  check "and up again" '"body":"open"' "$(daravel request /open)"
  dartisan down --secret=rahasia --retry=60 --refresh=15 >/dev/null
  check "Laravel is down with Daravel" '"status":503,"retry":"60","refresh":"15"' "$(laravel request /open)"
  cookie=$(sed -E 's/.*"cookies":"([^"]*)".*/\1/' <<<"$(laravel request /rahasia)")
  check "Daravel's secret opens Laravel" '"body":"open"' "$(laravel request /open "$cookie")"
  dartisan up >/dev/null
  check "and up again" '"body":"open"' "$(laravel request /open)"

  echo " models"
  laravel note-write >/dev/null
  daravel note-write >/dev/null
  same "Daravel reads Laravel's as Laravel does" "$(laravel note-read L)" "$(daravel note-read L)"
  same "Laravel reads Daravel's as Daravel does" "$(daravel note-read D)" "$(laravel note-read D)"
  check "with every cast" '"title":"D","secret":"rahasia é","secrets":{"a":1,"b":["c"]},"options":{"x":null,"y":"é/"},"done":true,"price":"12.50","due_at":"2026-03-01T08:09:10.000000Z","day":"2026-03-02T00:00:00.000000Z"' "$(laravel note-read D)"
  same "Daravel does not see what Laravel deleted" 'null' "$(daravel note-read "L deleted")"
  same "Laravel does not see what Daravel deleted" 'null' "$(laravel note-read "D deleted")"
  check "Daravel restores it" '"restored":true' "$(daravel note-restore "L deleted")"
  check "Laravel restores it" '"restored":true' "$(laravel note-restore "D deleted")"

  # The hour New York has twice, the first time after the one it has not, and
  # a day that is another one in UTC.
  times=2026-11-01T05:30:00Z,2026-11-01T06:30:00Z,2026-03-08T07:30:00Z,2026-01-14T20:00:00Z
  for zone in Asia/Makassar America/New_York; do
    sql "delete from visits"
    laravel visits "$zone" L "$times" >/dev/null
    daravel visits "$zone" D "$times" >/dev/null
    # A DATE of a server keeps the day alone; SQLite keeps the text it gets.
    stored="select at, date(day) as day, level from visits where side ="
    same "$zone: Daravel stores the dates and enums Laravel stores" "$(rows "$stored 'L' order by id")" "$(rows "$stored 'D' order by id")"
    # Written by hand: a time that New York's clocks skip.
    sql "insert into visits (side, at, day, level) values ('L', '2026-03-08 02:30:00', '2026-03-08', 'high')"
    same "and reads them as Laravel does" "$(laravel visits "$zone" L)" "$(daravel visits "$zone" L)"
    same "and Laravel reads Daravel's as Daravel does" "$(daravel visits "$zone" D)" "$(laravel visits "$zone" D)"
  done

  echo " cursors"
  first=$(laravel page)
  same "the first page" "$first" "$(daravel page)"
  next=$(field next <<<"$first")
  second=$(laravel page "$next")
  same "the second, by Laravel's cursor" "$second" "$(daravel page "$next")"
  previous=$(field previous <<<"$second")
  # Laravel 8 and 9 turn the rows of a page around on the way back.
  [ "$major" -lt 10 ] || same "and back" "$(laravel page "$previous")" "$(daravel page "$previous")"
done

[ $status -eq 0 ] && echo "All Laravel tables checks passed." || echo "Some Laravel tables checks failed."
exit $status
