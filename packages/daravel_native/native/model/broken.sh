#!/bin/sh
# Takes each repair of build.rs out, one at a time: the model has to find the
# fault each time, from what Dart and the peers can see alone.
set -eu
cd "$(dirname "$0")"
log=$(mktemp)
trap 'rm -f "$log"' EXIT
for pair in place:two-sockets unread:one-client ended:one-client pause:one-socket \
  adopt:client-and-socket half:parts times:slow place-of-upgraded:limit taken:times idle:times; do
  name=${pair%:*}
  BREAK=$name cargo build --release --locked --quiet
  if OUTSIDE=1 "${CARGO_TARGET_DIR:-target}/release/daravel_native_model" "${pair#*:}" 12 "${1:-1}" > "$log"; then
    echo "without $name: NOT found"
    exit 1
  fi
  sed -n "s/^.*: FAULT/without $name: found/p" "$log"
done
