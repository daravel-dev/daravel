#!/usr/bin/env bash
# Scenario F of the media library bench: libvips's command-line tools on
# the same 24 MP JPEG and the same three outputs, as an external
# reference outside Daravel (no FFI). Linux and Docker.
#
#   bench/build/medialibrary_bench/bundle/bin/medialibrary_bench generate \
#     --out=bench/build/media-input
#   bash bench/vips/run.sh bench/build/media-input bench/results/<date>-medialibrary/raw
#
# It builds daravel-bench-vips:local from bench/vips/Dockerfile (Debian
# bookworm-slim, libvips-tools), then for each configuration below starts
# a container named daravel-bench-vips with --cpus, runs bench/vips/sets.sh
# in it and removes it. The image is kept. RUNS (20) and BATCH_RUNS (5)
# set the runs; PAUSE (10) the seconds between configurations.
set -euo pipefail

INPUT=$(cd "${1:?input directory with photo-24mp.jpg}" && pwd)
OUT=${2:?output directory}
RUNS=${RUNS:-20}
BATCH_RUNS=${BATCH_RUNS:-5}
PAUSE=${PAUSE:-10}
IMAGE=daravel-bench-vips:local
NAME=daravel-bench-vips
HERE=$(cd "$(dirname "$0")" && pwd)
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
WORK=$(mktemp -d "${TMPDIR:-/tmp}/daravel-bench-vips.XXXXXX")
trap 'docker rm -f "$NAME" > /dev/null 2>&1 || true; rm -rf "$WORK"' EXIT

docker build -q -t "$IMAGE" "$HERE" > /dev/null
{
  echo "image:   $IMAGE ($(docker image inspect -f '{{.Id}}' "$IMAGE"))"
  echo "libvips: $(docker run --rm "$IMAGE" vips --version)"
  echo "debian:  $(docker run --rm "$IMAGE" cat /etc/debian_version)"
  # The count itself is a machine detail; only whether it is the host's.
  if [ "$(docker run --rm --cpus=1 "$IMAGE" nproc)" = "$(nproc)" ]; then
    echo "nproc in the container: the host's CPU count (--cpus sets a CPU quota, not the CPUs a process may run on)"
  else
    echo "nproc in the container: fewer CPUs than the host's"
  fi
} > "$OUT/vips-environment.txt"
cat "$OUT/vips-environment.txt"

# label cpus concurrency(default|N) mode sets parallel runs warmup
CONFIGS=(
  "F-start 1 default start 1 1 $RUNS 2"
  "F-thumbnail-c1 1 1 thumbnail 1 1 $RUNS 2"
  "F-thumbnail-default 1 default thumbnail 1 1 $RUNS 2"
  "F-resize-c1 1 1 resize 1 1 $RUNS 2"
  "F-resize-default 1 default resize 1 1 $RUNS 2"
  "F-batch8-p2-c1 2 1 thumbnail 8 2 $BATCH_RUNS 1"
  "F-batch8-p2-default 2 default thumbnail 8 2 $BATCH_RUNS 1"
  "F-batch8-p4-c1 4 1 thumbnail 8 4 $BATCH_RUNS 1"
)
for config in "${CONFIGS[@]}"; do
  read -r label cpus concurrency mode sets parallel runs warmup <<< "$config"
  env=()
  if [ "$concurrency" != default ]; then env=(-e "VIPS_CONCURRENCY=$concurrency"); fi
  docker rm -f "$NAME" > /dev/null 2>&1 || true
  # As the caller's user, so the files left in $WORK are the caller's.
  docker run -d --name "$NAME" --user "$(id -u):$(id -g)" --cpus="$cpus" \
    "${env[@]}" -v "$INPUT:/in:ro" -v "$WORK:/out" "$IMAGE" sleep infinity \
    > /dev/null
  echo "$label: --cpus=$cpus VIPS_CONCURRENCY=$concurrency $mode, $sets set(s), $parallel at a time"
  {
    echo "# $label: --cpus=$cpus VIPS_CONCURRENCY=$concurrency mode=$mode sets=$sets parallel=$parallel runs=$runs warmup=$warmup"
    docker exec "$NAME" sets "$mode" "$sets" "$parallel" "$runs" "$warmup"
  } > "$OUT/$label.txt"
  if [ "$mode" != start ]; then
    docker exec "$NAME" sh -c 'for f in /out/1-*.jpg; do printf "%s " "$(basename "$f")"; vipsheader "$f"; done' \
      >> "$OUT/$label.txt"
  fi
  docker rm -f "$NAME" > /dev/null
  sleep "$PAUSE"
done
