#!/usr/bin/env bash
# Copies from the results of run.sh what a published result keeps
# (bench/results/2026-12-13-chirper is one), after chirper_summary.dart has
# written each run's metrics.json:
#
#   bash bench/chirper-run/publish.sh <out> <dir>
#
# Left out are k6's samples (hundreds of megabytes a ramp; metrics.json is
# computed from them), its HTML report, the app's log, and Laravel's
# benchmark.js, which has no licence to pass on. The cgroup samples are
# gzipped.
set -euo pipefail
OUT=$(cd "${1:?usage: publish.sh <out> <dir>}" && pwd)
DEST=${2:?usage: publish.sh <out> <dir>}
mkdir -p "$DEST"
DEST=$(cd "$DEST" && pwd)

for kind in smoke runs; do
  [ -d "$OUT/$kind" ] || continue
  while IFS= read -r run; do
    from=$OUT/$run
    to=$DEST/$run
    mkdir -p "$to"
    for name in app-state.txt dataset.txt end-utc.txt engine.txt \
      feed-headers.txt k6-exit.txt k6-stderr.txt k6-version.txt metrics.json \
      start-utc.txt summary.txt; do
      [ ! -f "$from/$name" ] || cp "$from/$name" "$to/$name"
    done
    for csv in "$from"/stats-*.csv; do
      [ ! -f "$csv" ] || gzip -9 -n -c "$csv" > "$to/$(basename "$csv").gz"
    done
    [ -f "$to/metrics.json" ] || echo "$run has no metrics.json" >&2
  done < <(cd "$OUT" && find "$kind" -name dataset.txt -exec dirname {} \; | sort)
done
