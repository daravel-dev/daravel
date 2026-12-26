#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
sed 's/worker = "draining" .*request # "held" /worker = "draining" /' Stop.tla > "$work/Stop.tla"
rc=0
bash check.sh Control "$work/Stop.tla" > "$work/log" 2>&1 || rc=$?
cat "$work/log"
[[ $rc = 12 ]] && grep -q 'Invariant Kept is violated' "$work/log"
