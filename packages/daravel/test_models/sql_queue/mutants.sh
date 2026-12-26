#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
sed 's/IF lock = "mine"/IF lock # "none"/' SqlQueue.tla > "$work/SqlQueue.tla"
rc=0
bash check.sh Control "$work/SqlQueue.tla" > "$work/log" 2>&1 || rc=$?
cat "$work/log"
[[ $rc = 12 ]] && grep -q 'Invariant OwnerOnly is violated' "$work/log"
