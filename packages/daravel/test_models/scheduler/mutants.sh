#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

# mutant <the invariant that it breaks> <what sed makes of the model>
mutant() {
  sed "$2" Schedule.tla > "$work/Schedule.tla"
  if cmp -s Schedule.tla "$work/Schedule.tla"; then
    echo "Changes nothing: $2" >&2
    return 1
  fi
  local rc=0
  bash check.sh Control "$work/Schedule.tla" > "$work/log" 2>&1 || rc=$?
  cat "$work/log"
  [[ $rc = 12 ]] && grep -q "Invariant $1 is violated" "$work/log"
}

# A release that asks not whose lock it is.
mutant OwnerOnly 's/IF owner = i/IF owner # 0/'
# An attempt that was refused gives its minute back only when it was stopped.
mutant Returned '/pc\[i\] = "busy"$/,/UNCHANGED/ s/State(i,"return")/State(i,IF i \\in stopped THEN "return" ELSE "skipped")/'
