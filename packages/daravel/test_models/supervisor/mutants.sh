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
mutant ExitCode 's/THEN 1 ELSE CutOff(code)$/THEN code ELSE CutOff(code)/'
mutant ExitCode 's/THEN serves .* way # "signal"/THEN serves/'
mutant ExitCode 's/THEN serves .* way # "signal"/THEN way # "signal"/'
mutant ExitCode 's/ELSE way # "killed"/ELSE TRUE/'
# A 13 that hides a crash.
mutant ExitCode 's/^CutOff(c) == IF tells .* c = 0 THEN/CutOff(c) == IF tells THEN/'
# A 13 that nobody asked for, for a stop in which all drained, or for a process
# that ended of the SIGTERM of the stop before it had served anything.
mutant Told 's/^CutOff(c) == IF tells .* c = 0 THEN/CutOff(c) == IF c = 0 THEN/'
mutant Told 's/= "done" .* Left THEN CutOff/= "done" THEN CutOff/'
mutant Told 's/IF ~Stopping .* way = "deaf" THEN code/IF ~Stopping THEN code ELSE IF way = "deaf" THEN CutOff(code)/'
# One that did not drain, without a word: a crash of one that a swap has
# replaced, at the limit of its own drain, at the end of the stop, there one
# that a swap was starting or was stopping.
mutant Told 's/THEN 1 ELSE CutOff(code)$/THEN 1 ELSE IF way = "crash" THEN code ELSE CutOff(code)/'
mutant Told 's/IF Stopping THEN CutOff(code) ELSE code$/code/'
mutant Told 's/THEN CutOff(code) ELSE code$/THEN code ELSE code/'
mutant Told 's/^Left == .*/Left == worker = "draining" \\\/ swap = "retiring"/'
mutant Told 's/^Left == .*/Left == worker = "draining" \\\/ swap = "probe"/'
