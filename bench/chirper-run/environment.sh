#!/usr/bin/env bash
# Prints environment.txt for a Chirper run: the kind of machine, versions,
# image digests and container limits; not the machine's name or address.
# Versions come from where they are pinned (pubspec.lock, the Dockerfiles,
# images.sh, upstream's lock files) or from the image itself. Its
# containers run on SPARE_CPUS (15), off the cores of a run in progress.
#
#   WORK=/some/dir bash bench/chirper-run/environment.sh > environment.txt
#
# with the APP_CPUS, DB_CPUS, PROXY_CPUS, K6_CPUS, K6_MEMORY, NOFILE and
# APPS that run.sh was given.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
WORK=${WORK:?set WORK (the directory build.sh used)}
P=daravel-bench-chirper
# shellcheck source=bench/chirper-run/images.sh
. "$HERE/images.sh"
run_in() { # docker-run-arguments...
  docker run --rm --name "$P-env" --network none \
    --cpuset-cpus="${SPARE_CPUS:-15}" "$@" 2>/dev/null | tr -d '\r'
}
in_image() { # image command
  run_in --entrypoint sh "$1" -c "$2"
}
lock() { # package
  awk -v p="  $1:" '$0==p{f=1} f && /version:/{gsub(/"/,"",$2); print $2; exit}' \
    "$REPO/bench/chirper/pubspec.lock"
}
base() { # dockerfile image: the first FROM of that image, with its digest
  awk -v name="$2:" '$1=="FROM" && index($2, name)==1 {print $2; exit}' "$1"
}
# 0 is 1 core, 1-2 is 2, 0,4-5 is 3.
cores_of() { # cpuset
  local part count=0
  for part in ${1//,/ }; do
    count=$((count + ${part#*-} - ${part%-*} + 1))
  done
  echo "$count core$([ "$count" = 1 ] || echo s) ($1)"
}

dirty=$(git -C "$REPO" status --porcelain -- bench/chirper bench/chirper-run | head -1)
# systemd-detect-virt prints "none" and exits 1 on bare metal.
virtualised=$(systemd-detect-virt 2>/dev/null || true)
echo "date:          $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "commit:        $(git -C "$REPO" rev-parse HEAD)${dirty:+ with bench/chirper and bench/chirper-run not yet committed}"
echo "machine:       $(uname -m) $(uname -sr), $(lscpu | sed -n 's/^Model name: *//p' | head -1), $(lscpu -p=CORE,SOCKET | grep -v '^#' | sort -u | wc -l) cores, $(nproc --all) threads, $(free -g | awk '/^Mem:/ {print $2}') GiB, virtualised: ${virtualised:-unknown}"
echo "docker:        $(docker version --format '{{.Server.Version}}'), pinned cores"
echo "upstream:      laravel/laravel-framework-benchmarking-2026@$(sed -n 's/^COMMIT=//p' "$HERE/fetch.sh") (files checked by bench/chirper-run/upstream.sha256)"
echo "daravel:       daravel $(lock daravel), daravel_mysql $(lock daravel_mysql), daravel_native $(lock daravel_native), dartisan_cli $(lock dartisan_cli), mysql_dart $(v=$(lock mysql_dart); echo "${v:-vendored in daravel_mysql}") (pub.dev, bench/chirper/pubspec.lock)"
echo "dart:          AOT ($(base "$REPO/bench/chirper/Dockerfile" dart), on $(base "$REPO/bench/chirper/Dockerfile" debian))"
echo "laravel php:   $(in_image "$P-laravel-php:local" 'cd /srv/app && php artisan --version'), octane $(in_image "$P-laravel-php:local" "cd /srv/app && php -r 'echo json_decode(file_get_contents(\"vendor/composer/installed.json\"), true)[\"packages\"][array_search(\"laravel/octane\", array_column(json_decode(file_get_contents(\"vendor/composer/installed.json\"), true)[\"packages\"], \"name\"))][\"version\"];'")"
echo "php:           $(in_image "$P-laravel-php:local" 'php -v | head -1')"
echo "frankenphp:    $(in_image "$P-laravel-php:local" 'frankenphp version') ($(base "$HERE/laravel-php.Dockerfile" dunglas/frankenphp))"
echo "laravel go:    go.laravel.com $(awk '$1=="require" && $2=="go.laravel.com"{print $3}' "$WORK/upstream/laravel-go/go.mod") ($(base "$HERE/laravel-go.Dockerfile" golang), on $(base "$HERE/laravel-go.Dockerfile" alpine))"
echo "laravel rust:  laravel-rust $(awk '/^name = "laravel-rust"$/{getline; gsub(/"/,"",$3); print $3}' "$WORK/upstream/laravel-rust/Cargo.lock") ($(base "$HERE/laravel-rust.Dockerfile" rust), on $(base "$HERE/laravel-rust.Dockerfile" debian))"
echo "mysql:         $(in_image "$MYSQL_IMAGE" 'mysqld --version') ($MYSQL_IMAGE)"
echo "caddy:         $(in_image "$CADDY_IMAGE" 'caddy version') ($CADDY_IMAGE)"
echo "k6:            $(run_in "$K6_IMAGE" version | head -1) ($K6_IMAGE)"
for app in daravel laravel-php laravel-go laravel-rust; do
  echo "image $app: $(docker image inspect --format '{{.Id}}, {{.Os}}/{{.Architecture}}' "$P-$app:local")"
done
echo "apps:          ${APPS:-daravel daravel-native laravel-php laravel-go laravel-rust} (daravel-native: the daravel image with DARAVEL_ENGINE=native)"
echo "limits:        app $(cores_of "${APP_CPUS:-8}"), 4 GiB; MySQL $(cores_of "${DB_CPUS:-9-10}"), 4 GiB, fresh per run; proxy $(cores_of "${PROXY_CPUS:-11-12}"), 2 GiB, fresh per run; k6 $(cores_of "${K6_CPUS:-13-14}"), ${K6_MEMORY:-8g}; nofile ${NOFILE:-65536:524288} (k6 65536)"
echo "network:       one internal Docker network, no published ports, plain HTTP"
