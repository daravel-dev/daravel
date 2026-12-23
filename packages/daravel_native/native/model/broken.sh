#!/bin/sh
# Takes each repair of build.rs out, one at a time: the model has to find the
# fault each time, from what Dart and the peers can see alone.
set -eu
cd "$(dirname "$0")"
for name in place unread ended pause adopt; do
  BREAK=$name cargo build --release --locked --quiet
  if OUTSIDE=1 "${CARGO_TARGET_DIR:-target}/release/daravel_native_model" all 7 "${1:-1}" > "${TMPDIR:-/tmp}/model-$name.$$"; then
    echo "$name: NOT found"
    exit 1
  fi
  grep -m 1 FAULT "${TMPDIR:-/tmp}/model-$name.$$" | sed "s/^/without $name: /"
  rm "${TMPDIR:-/tmp}/model-$name.$$"
done
