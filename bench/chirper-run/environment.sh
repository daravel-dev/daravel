#!/usr/bin/env bash
# Prints environment.txt for a Chirper run: versions, image digests and
# container limits. Nothing about the machine beyond its kind. Its
# containers run on SPARE_CPUS (15), off the cores of a run in progress.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
P=daravel-bench-chirper
digest() { docker image inspect --format '{{index .RepoDigests 0}}' "$1" 2>/dev/null || echo "$1 (no digest)"; }
in_image() { # image command
  docker run --rm --name "$P-env" --network none --cpuset-cpus="${SPARE_CPUS:-15}" --entrypoint sh "$1" -c "$2" 2>/dev/null | tr -d '\r'
}
lock() { awk -v p="  $1:" '$0==p{f=1} f && /version:/{gsub(/"/,"",$2); print $2; exit}' "$REPO/bench/chirper/pubspec.lock"; }

echo "date:          $(date -u +%Y-%m-%dT%H:%M:%SZ)"
dirty=$(git -C "$REPO" status --porcelain -- bench/chirper bench/chirper-run | head -1)
echo "commit:        $(git -C "$REPO" rev-parse HEAD)${dirty:+ with bench/chirper and bench/chirper-run not yet committed}"
echo "machine:       x86_64 Linux, Docker $(docker version --format '{{.Server.Version}}'), pinned cores"
echo "upstream:      laravel/laravel-framework-benchmarking-2026@820bd6cde24f4b7cd7d0956874f724309ea0cb3e (files checked by bench/chirper-run/upstream.sha256)"
echo "daravel:       daravel $(lock daravel), daravel_mysql $(lock daravel_mysql), dartisan_cli $(lock dartisan_cli), mysql_dart $(v=$(lock mysql_dart); echo "${v:-4.0.1 vendored in daravel_mysql}") (pub.dev, bench/chirper/pubspec.lock)"
echo "dart:          3.14.2, AOT (dart:3.14.2@sha256:5785392039a40391f13e9c437676e9801b2457e9345d62d262e00b4ac6c4b591)"
echo "laravel php:   $(in_image "$P-laravel-php:local" 'cd /srv/app && php artisan --version'), octane $(in_image "$P-laravel-php:local" "cd /srv/app && php -r 'echo json_decode(file_get_contents(\"vendor/composer/installed.json\"), true)[\"packages\"][array_search(\"laravel/octane\", array_column(json_decode(file_get_contents(\"vendor/composer/installed.json\"), true)[\"packages\"], \"name\"))][\"version\"];'")"
echo "php:           $(in_image "$P-laravel-php:local" 'php -v | head -1')"
echo "frankenphp:    $(in_image "$P-laravel-php:local" 'frankenphp version')"
echo "laravel go:    go.laravel.com $(awk '$1=="require" && $2=="go.laravel.com"{print $3}' "$WORK/upstream/laravel-go/go.mod") (golang:1.27.4-alpine3.23)"
echo "laravel rust:  laravel-rust $(awk '/^name = "laravel-rust"$/{getline; gsub(/"/,"",$3); print $3}' "$WORK/upstream/laravel-rust/Cargo.lock") (rust:1.99.1-slim-trixie)"
echo "mysql:         $(in_image "$(digest mysql:8.4.13)" 'mysqld --version') ($(digest mysql:8.4.13))"
echo "caddy:         $(in_image "$(digest caddy:2.11.9-alpine)" 'caddy version') ($(digest caddy:2.11.9-alpine))"
echo "k6:            $(docker run --rm --name "$P-env" --network none --cpuset-cpus="${SPARE_CPUS:-15}" "$(digest grafana/k6:2.3.0)" version) ($(digest grafana/k6:2.3.0))"
for app in daravel laravel-php laravel-go laravel-rust; do
  echo "image $app: $(docker image inspect --format '{{.Id}}' "$P-$app:local")"
done
echo "limits:        app 1 core (cpuset ${APP_CPUS:-8}), 4 GiB; MySQL 2 cores (${DB_CPUS:-9-10}), 4 GiB, fresh per run; proxy 2 cores (${PROXY_CPUS:-11-12}), 2 GiB, fresh per run; k6 2 cores (${K6_CPUS:-13-14}), 8 GiB; nofile ${NOFILE:-65536:524288} (k6 65536)"
echo "network:       one internal Docker network, no published ports, plain HTTP"
