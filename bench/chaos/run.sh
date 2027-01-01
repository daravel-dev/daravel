#!/usr/bin/env bash
# run.sh <folder for what is kept> <options of chaos.dart> [-- <options of the next run> ...]
# From the root of the repository, on Linux, not as root: builds the application
# (again only when its sources changed), fetches PostgreSQL and Valkey once, and
# does the runs one after the other. Exit code 1 when a judge said no.
set -euo pipefail
work=$1; shift
mkdir -p "$work"
programs=$(bash bench/chaos/servers.sh "$work/servers")
stamp=$(find packages/*/lib packages/*/hook bench/chaos/app pubspec.lock -type f 2>/dev/null | LC_ALL=C sort | xargs sha256sum | sha256sum)
if [ "$(cat "$work/stamp" 2>/dev/null)" != "$stamp" ]; then
  (cd bench && dart build cli -t chaos/app/server.dart -o "$work/app.new" >"$work/build.log" 2>&1) || { tail -n 20 "$work/build.log"; exit 2; }
  rm -rf "$work/app"; mv "$work/app.new" "$work/app"; printf '%s' "$stamp" >"$work/stamp"
fi
code=0 options=()
run() {
  echo "=== ${options[*]}"
  dart run bench/chaos/chaos.dart --server="$work/app/bundle/bin/server" --programs="$programs" "${options[@]}" || code=1
}
for argument in "$@"; do
  if [ "$argument" = -- ]; then run; options=(); else options+=("$argument"); fi
done
run
exit $code
