#!/usr/bin/env bash
# Builds the four Chirper images: Daravel's (bench/chirper) and Laravel's
# PHP, Go and Rust apps, fetched by fetch.sh at the pinned commit.
#
#   WORK=/some/dir BUILD_CPUS=8-15 bash bench/chirper-run/build.sh [apps]
#
# apps: any of daravel laravel-php laravel-go laravel-rust (default: all).
# The builds use Docker's classic builder, the only one that takes
# --cpuset-cpus and --memory, so a build stays on BUILD_CPUS. That builder
# is deprecated: BUILD_CPUS= (empty) builds with Docker's present one, on
# every core, for a machine that does nothing else.
#
# `daravel` is one image for both engines (run.sh's daravel and
# daravel-native).
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
WORK=${WORK:?set WORK to a directory for the upstream checkout and build contexts}
BUILD_CPUS=${BUILD_CPUS-8-15}
APPS=${*:-daravel laravel-php laravel-go laravel-rust}

mkdir -p "$WORK"
bash "$HERE/fetch.sh" "$WORK/upstream"

build() { # tag context dockerfile
  if [ -n "$BUILD_CPUS" ]; then
    DOCKER_BUILDKIT=0 docker build -q --cpuset-cpus="$BUILD_CPUS" --memory=8g \
      -t "$1" -f "$3" "$2" >/dev/null
  else
    DOCKER_BUILDKIT=1 docker build --progress=plain -t "$1" -f "$3" "$2"
  fi
  echo "built $1"
}

for app in $APPS; do
  case "$app" in
    daravel)
      build daravel-bench-chirper-daravel:local "$REPO/bench/chirper" \
        "$REPO/bench/chirper/Dockerfile" ;;
    laravel-php | laravel-go | laravel-rust)
      # The verified files and our entrypoint, nothing else.
      ctx="$WORK/context/$app"
      rm -rf "$ctx"
      mkdir -p "$ctx"
      cp -a "$WORK/upstream/$app/." "$ctx/"
      cp "$HERE/$app-entrypoint.sh" "$ctx/chirper-entrypoint.sh"
      build "daravel-bench-chirper-$app:local" "$ctx" "$HERE/$app.Dockerfile" ;;
    *)
      echo "unknown app: $app" >&2
      exit 64 ;;
  esac
done
