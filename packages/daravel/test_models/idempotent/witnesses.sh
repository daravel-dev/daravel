#!/usr/bin/env bash
# witnesses.sh: the interesting ends must be reachable at all. Prints how many
# steps the shortest way to each has.
set -euo pipefail
cd -- "$(dirname -- "$0")"
log=$(mktemp)
trap 'rm -f -- "$log"' EXIT
while read -r cfg properties; do
  for property in $properties; do
    rc=0
    bash check.sh "$cfg" "$property" > "$log" 2>&1 || rc=$?
    if [[ $rc != 12 ]] || ! grep -Fq "Error: Invariant $property is violated." "$log"; then
      tail -n 30 "$log" >&2
      echo "Not reached: $cfg $property (exit $rc)" >&2
      exit 1
    fi
    printf '%-7s %-12s %s steps\n' "$cfg" "$property" \
      "$(($(grep -c '^State ' "$log") - 1))"
  done
done <<'CASES'
Fails NotDied NotStood NotAway NotLong NotDropped NotGaveUp NotReplayed NotLast NotOvertaken
Clocks NotClock
Others NotOther
Damage NotAnew
CASES
