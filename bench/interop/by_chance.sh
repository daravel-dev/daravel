#!/usr/bin/env bash
# Requests by chance, each asked of a real Laravel and of Daravel on one
# database (Linux and Docker; network access for Composer):
#
#   bash bench/interop/by_chance.sh
#   SEED=7 CASES=20000 PARTS=validation DATABASES=sqlite bash bench/interop/by_chance.sh
#   CASE='{"kind":"validation","rules":{"a":"int"},"data":{}}' bash bench/interop/by_chance.sh
#
# A. validation: rules and input; what passes, validated() and the 422 body.
# B. query: queries of models and tables, their relations and pages; the JSON.
# C. write: models and pivot tables; what each call gives, and the rows.
#
# by_chance.dart makes the cases from SEED (each has a seed of its own, which
# is shown), asks by_chance.php, compares, and makes a case that differs as
# small as it can. What the guide says is done otherwise is not asked. Each
# part ends after SECONDS_EACH, and fails when it asked fewer than CASES.
set -uo pipefail

WORK=${WORK:-$HOME/daravel-bench}
REPO=$(cd "$(dirname "$0")/../.." && pwd)
VERSIONS=${VERSIONS:-13}
DATABASES=${DATABASES:-sqlite pgsql mysql}
PARTS=${PARTS:-validation query write}
SEED=${SEED:-$(date +%Y%m%d)}
CASES=${CASES:-1000}
SECONDS_EACH=${SECONDS_EACH:-300}
DART_IMAGE=${DART_IMAGE:-dart:stable}
. "$REPO/bench/interop/laravel_image.sh"

# Created here first: a directory Docker creates for a mount is root's.
mkdir -p "$WORK" || exit 1
docker run --rm -v "$WORK:/w" "$DART_IMAGE" rm -rf /w/src >/dev/null || exit 1
mkdir -p "$WORK/src" "$WORK/pub-cache" || exit 1
tar -C "$REPO" --exclude=.git --exclude=.dart_tool --exclude=build \
  --exclude=node_modules --exclude='docs/reviews' --exclude='docs/external-reviews' -cf - . |
  tar -C "$WORK/src" -xf - || exit 1

stop() { docker rm -f chance-database >/dev/null 2>&1; }
trap stop EXIT
start() { # database: its container, and the settings of both sides
  stop
  settings=(-e DB_HOST=127.0.0.1 -e DB_DATABASE=chance -e DB_USERNAME=chance -e DB_PASSWORD=secret)
  case $1 in
  sqlite)
    settings=(-e DB_CONNECTION=sqlite -e DB_DATABASE=/tmp/chance.sqlite)
    docker run -d --name chance-database "$image" sleep infinity >/dev/null
    return
    ;;
  pgsql)
    settings+=(-e DB_CONNECTION=pgsql -e DB_PORT=5432)
    docker run -d --name chance-database -e POSTGRES_USER=chance -e POSTGRES_PASSWORD=secret \
      -e POSTGRES_DB=chance postgres:16 >/dev/null
    ready=(pg_isready -h 127.0.0.1 -U chance)
    ;;
  mysql)
    settings+=(-e DB_CONNECTION=mysql -e DB_PORT=3306)
    docker run -d --name chance-database -e MYSQL_ROOT_PASSWORD=secret -e MYSQL_DATABASE=chance \
      -e MYSQL_USER=chance -e MYSQL_PASSWORD=secret mysql:8.4 >/dev/null
    ready=(mysqladmin ping -h 127.0.0.1 -uchance -psecret)
    ;;
  esac
  for _ in $(seq 1 90); do
    docker exec chance-database "${ready[@]}" >/dev/null 2>&1 && return
    sleep 1
  done
  echo "FAIL $1 did not start"
  return 1
}

for major in $VERSIONS; do
  image="daravel-interop-chance-$major"
  # Laravel's image, with the drivers of the servers, and Dart beside PHP.
  image_for "$major" && timeout 900 docker build --network=host -q -t "$image" - >/dev/null <<DOCKER || {
FROM daravel-interop-laravel-$major
COPY --from=$DART_IMAGE /usr/lib/dart /usr/lib/dart
ENV PATH="/usr/lib/dart/bin:\$PATH"
RUN apt-get update -qq && apt-get install -qq -y libpq-dev >/dev/null && docker-php-ext-install pdo_pgsql pdo_mysql >/dev/null
DOCKER
    echo "FAIL Laravel $major: the image did not build"
    status=1
    continue
  }
  for database in $DATABASES; do
    echo "== Laravel $major, $database"
    start "$database" || {
      status=1
      continue
    }
    docker run --rm --network container:chance-database -v "$WORK/src:/src" \
      -v "$WORK/pub-cache:/root/.pub-cache" -w /src/bench "${settings[@]}" \
      -e APP_ENV=local -e APP_KEY="base64:$(printf 'interop-key-%020d' 1 | base64)" \
      -e CACHE_STORE=array -e SESSION_DRIVER=array -e QUEUE_CONNECTION=sync -e LOG_CHANNEL=null \
      "$image" sh -c '
        # Twice: a download that hangs is not waited for.
        timeout -k 15 240 dart pub get >/tmp/pub.txt 2>&1 ||
          timeout -k 15 240 dart pub get >/tmp/pub.txt 2>&1 || { tail -5 /tmp/pub.txt; exit 2; }
        touch /tmp/chance.sqlite
        exec dart run bin/by_chance.dart --judge="php interop/by_chance.php" "$@"' sh \
      $PARTS --seed="$SEED" --cases="$CASES" --seconds="$SECONDS_EACH" ${CASE:+"--case=$CASE"} || status=1
  done
done

[ $status -eq 0 ] && echo "Laravel and Daravel answered the same." || echo "Some answers differ, or a side died."
exit $status
