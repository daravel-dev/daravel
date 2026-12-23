#!/usr/bin/env bash
# Only mutate temporary TLA+ copies. A baseline defect, timeout, or parse
# error must never count as detection of a removed guard.
set -euo pipefail
cd -- "$(dirname -- "$0")"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

./check.sh Control >"$work/control" 2>&1 || { cat "$work/control"; exit 1; }
grep -Fq 'Model checking completed. No error has been found.' "$work/control"
echo 'Control passed'
grep -E 'states generated|^Finished in ' "$work/control"

remove_guard() {
  local tag=$1 test=$2 action=$3 alarm=$4 rc=0
  local log="$work/$tag.log"
  # Replace exactly one marked predicate, leaving the observer untouched.
  awk -v marker="$tag fence" -v test="$test" '
    index($0,marker) {
      pos=index($0,test)
      if (!pos) exit 2
      $0=substr($0,1,pos-1) "TRUE" substr($0,pos+length(test))
      count++
    }
    { print }
    END { if(count!=1) exit 2 }
  ' Queue.tla > "$work/Queue.tla"
  ./check.sh mutant "$work/Queue.tla" >"$log" 2>&1 || rc=$?
  if [[ $rc != 12 ]] || ! grep -Fq 'Error: Invariant Guarded is violated.' "$log" ||
     ! grep '^State ' "$log" | tail -1 | grep -Fq "<$action" ||
     ! grep -Fq "alarm = \"$alarm\"" "$log"; then
    cat "$log" >&2
    echo "Unexpected result for $tag (exit $rc)" >&2
    exit 1
  fi
  echo "$tag detected after $(($(grep -c '^State ' "$log") - 1)) transitions"
}

# The scripts _touch, _release, _delete, _reclaim and _push of RedisQueue.
remove_guard touch 'Same(i)' Extend mismatch
remove_guard release 'Same(i)' Release mismatch
remove_guard delete 'Same(i)' DeleteOwned mismatch
remove_guard reclaim 'attempts = report.a' Reclaim mismatch
remove_guard push 'q = "gone"' RetryPush overwrite
