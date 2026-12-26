#!/bin/sh
# Takes each repair of build.rs out, one at a time: the model has to find the
# fault each time, from what Dart and the peers can see alone.
set -eu
cd "$(dirname "$0")"
log=$(mktemp)
trap 'rm -f "$log"' EXIT
for pair in place:two-sockets unread:one-client ended:one-client pause:one-socket \
  adopt:client-and-socket half:parts times:slow place-of-upgraded:limit taken:times idle:times \
  stall:one-client body:one-client parting:limit said:limit \
  idle-place:limit unserved:limit unserved-unread:limit left:leaving no-room:full \
  local-end:local local-left:local local-room:local \
  along:told tell-closed:told end-again:told-far words:words words:local deaf:words deaf:local \
  joined:one-client short-http:one-client short-pipe:one-socket short-pipe:local \
  census-ahead:one-client census-behind:one-client census-upgraded:limit \
  census-refused:failures refused-behind:failures census-adopt:failures \
  census-looks:forced census-said:forced census-waiting:forced census-full:forced \
  census-interrupted:failures census-done:forced census-begun:forced \
  left-place:leaving reset-place:leaving accept-tries:failures accept-time:failures \
  look-tries:failures body-search:slow-crowd:13 \
  behind:two-clients own-end:one-client; do
  name=${pair%%:*}
  scene=${pair#*:}
  depth=12
  # One takes more steps than that.
  case $scene in *:*) depth=${scene#*:} scene=${scene%:*} ;; esac
  # What only a kqueue brings about.
  case $name in behind | own-end) export KQUEUE=1 ;; esac
  # Through cargo, wherever it builds. A run that fails for another reason, or
  # does not start, has found nothing.
  BREAK=$name cargo build --release --locked --quiet
  BREAK=$name OUTSIDE=1 cargo run --release --locked --quiet -- "$scene" "$depth" "${1:-1}" > "$log" || true
  if ! grep -q ": FAULT" "$log"; then
    echo "without $name: NOT found"
    exit 1
  fi
  sed -n "s/^.*: FAULT/without $name: found/p" "$log"
done
