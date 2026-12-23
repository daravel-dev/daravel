#!/usr/bin/env bash
# witnesses.sh: what the README says is not promised must still be reachable.
# Prints how many steps the shortest trace has.
set -euo pipefail
cd -- "$(dirname -- "$0")"
log=$(mktemp)
trap 'rm -f -- "$log"' EXIT
while read -r cfg properties; do
  for property in $properties; do
    rc=0
    ./check.sh "$cfg" "$property" >"$log" 2>&1 || rc=$?
    if [[ $rc != 12 ]] || ! grep -Fq "Error: Invariant $property is violated." "$log"; then
      cat "$log" >&2
      echo "Unexpected result for $cfg $property (exit $rc)" >&2
      exit 1
    fi
    printf '%-8s %-15s %s steps\n' "$cfg" "$property" \
      "$(($(grep -c '^State ' "$log") - 1))"
  done
done <<'CASES'
Clear Cleared ClearCap
Direct Degraded DirectAnswer LostGrant
Locks ReuseRelease ReuseRefresh ReuseUndo
Order NormalCritical NormalBulk BulkCritical BulkNormal
Cleanup Orphan HealthPeer NoGhost
Stop SlowEnd
CASES
