#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
sed 's/IF owner = i/IF owner # 0/' Schedule.tla > "$work/Schedule.tla"
rc=0
bash check.sh Control "$work/Schedule.tla" > "$work/log" 2>&1 || rc=$?
cat "$work/log"
[[ $rc = 12 ]] && grep -q 'Invariant OwnerOnly is violated' "$work/log"
