#!/usr/bin/env bash
# Downloads Laravel's framework benchmark (the Chirper apps and the k6
# script) at the commit the post measured, checks every file used against
# upstream.sha256, and lays out one build context per app:
#
#   bash bench/chirper-run/fetch.sh <dir>
#
#   <dir>/repo/                 the checkout at $COMMIT
#   <dir>/laravel-php/ ...      only the files listed in upstream.sha256
#   <dir>/k6/benchmark.js
#
# The upstream repository has no licence, so none of its files are kept in
# this repository: only their paths and SHA-256 sums.
set -euo pipefail

REPO_URL=${REPO_URL:-https://github.com/laravel/laravel-framework-benchmarking-2026.git}
COMMIT=820bd6cde24f4b7cd7d0956874f724309ea0cb3e
HERE=$(cd "$(dirname "$0")" && pwd)
DEST=${1:?usage: fetch.sh <dir>}
mkdir -p "$DEST"
DEST=$(cd "$DEST" && pwd)

if [ ! -d "$DEST/repo/.git" ]; then
  git init -q "$DEST/repo"
  git -C "$DEST/repo" remote add origin "$REPO_URL"
fi
git -C "$DEST/repo" fetch -q --depth 1 origin "$COMMIT"
git -C "$DEST/repo" -c advice.detachedHead=false checkout -q --force "$COMMIT"
[ "$(git -C "$DEST/repo" rev-parse HEAD)" = "$COMMIT" ]

# Every file we build from or run, by its SHA-256.
(cd "$DEST/repo" && sha256sum --quiet --strict -c "$HERE/upstream.sha256")

for dir in laravel-php laravel-go laravel-rust k6; do
  rm -rf "${DEST:?}/$dir"
done
# Only the listed files reach a build context.
awk '{print $2}' "$HERE/upstream.sha256" |
  tar -C "$DEST/repo" -cf - -T - | tar -C "$DEST" -xf -
echo "upstream $COMMIT: $(wc -l < "$HERE/upstream.sha256") files verified in $DEST"
