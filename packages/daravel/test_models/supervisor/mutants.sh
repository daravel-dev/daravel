#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

# mutant <the invariant that it breaks> <what sed makes of the model>
mutant() {
  sed "$2" Stop.tla > "$work/Stop.tla"
  if cmp -s Stop.tla "$work/Stop.tla"; then
    echo "Changes nothing: $2" >&2
    return 1
  fi
  local rc=0
  bash check.sh Control "$work/Stop.tla" > "$work/log" 2>&1 || rc=$?
  cat "$work/log"
  [[ $rc = 12 ]] && grep -q "Invariant $1 is violated" "$work/log"
}

# A drain that does not wait for the handler.
mutant Kept 's/worker = "draining" .*request # "held" /worker = "draining" /'
# A stop that counts no crash, a process that a signal ended, one that a swap
# has replaced or not switched to, an isolate that was killed.
mutant ExitCode 's/THEN 1 ELSE code$/THEN code ELSE code/'
mutant ExitCode 's/THEN serves .* way # "signal"/THEN serves/'
mutant ExitCode 's/THEN serves .* way # "signal"/THEN way # "signal"/'
mutant ExitCode 's/ELSE way # "killed"/ELSE TRUE/'
