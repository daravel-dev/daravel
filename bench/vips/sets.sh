#!/bin/sh
# Inside the daravel-bench-vips container: makes the three conversions of
# the media library bench (300 x 200 cropped, 800 wide, 1600 wide, JPEG
# quality 75) from /in/photo-24mp.jpg into /out, COUNT sets per run,
# PARALLEL sets at a time, and prints one line per run:
#
#   run=<n> wall_us=<time of the run> max_rss_kb=<largest vips process>
#
#   sets MODE COUNT PARALLEL RUNS WARMUP
#
# MODE thumbnail: vipsthumbnail, which shrinks while it decodes the JPEG.
# MODE resize:    vips resize, which decodes every pixel of the original.
# MODE start:     `vips --version` alone, the cost of starting a process.
# Every set starts three vips processes (one in MODE start); their start
# is in the time. The peak RSS is of one process, not of the run.
set -eu
IN=/in/photo-24mp.jpg

if [ "$1" = one ]; then
  # One set: sets one MODE INDEX.
  MODE=$2 i=$3
  rss() { /usr/bin/time -a -o /out/rss -f %M "$@"; }
  case $MODE in
    thumbnail)
      rss vipsthumbnail "$IN" --size 300x200 --crop -o "/out/$i-thumb.jpg[Q=75]"
      rss vipsthumbnail "$IN" --size 800x -o "/out/$i-w800.jpg[Q=75]"
      rss vipsthumbnail "$IN" --size 1600x -o "/out/$i-w1600.jpg[Q=75]"
      ;;
    resize)
      rss vips resize "$IN" "/out/$i-thumb.jpg[Q=75]" 0.05
      rss vips resize "$IN" "/out/$i-w800.jpg[Q=75]" 0.13333333333333333
      rss vips resize "$IN" "/out/$i-w1600.jpg[Q=75]" 0.26666666666666666
      ;;
    start)
      rss vips --version > /dev/null
      ;;
    *)
      echo "unknown mode $MODE" >&2
      exit 64
      ;;
  esac
  exit 0
fi

MODE=$1 COUNT=$2 PARALLEL=$3 RUNS=$4 WARMUP=$5
run=0
while [ $run -lt $((WARMUP + RUNS)) ]; do
  rm -f /out/*
  : > /out/rss
  t0=$(date +%s%N)
  seq "$COUNT" | xargs -P "$PARALLEL" -I{} "$0" one "$MODE" {}
  t1=$(date +%s%N)
  if [ $run -ge "$WARMUP" ]; then
    echo "run=$((run - WARMUP + 1)) wall_us=$(((t1 - t0) / 1000)) max_rss_kb=$(sort -n /out/rss | tail -1)"
  fi
  run=$((run + 1))
done
