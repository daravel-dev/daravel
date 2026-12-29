#!/usr/bin/env bash
# mutants.sh: takes one guard after the other out of a copy of the model. TLC
# must then find the property that the guard is there for broken; an error in
# the copy, a timeout or another property does not count.
set -euo pipefail
cd -- "$(dirname -- "$0")"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

for cfg in Control Mixed Lost; do
  ./check.sh $cfg >"$work/$cfg" 2>&1 || { cat "$work/$cfg"; exit 1; }
  grep -Fq 'Model checking completed. No error has been found.' "$work/$cfg"
  echo "$cfg passed: $(grep -E '^[0-9]+ states generated' "$work/$cfg")"
done

# mutant <configuration> <marked line> <text> <other text> <broken property>
mutant() {
  local cfg=$1 tag=$2 log="$work/log" rc=0
  # In the one line with the mark, and there once. (From the environment: awk
  # reads the backslashes of a -v as escapes.)
  mark="$tag fence" from=$3 to=$4 awk '
    BEGIN { marker = "* " ENVIRON["mark"]; from = ENVIRON["from"]; to = ENVIRON["to"] }
    index($0, marker) {
      at = index($0, from)
      if (!at) exit 2
      $0 = substr($0, 1, at - 1) to substr($0, at + length(from))
      count++
    }
    { print }
    END { if (count != 1) exit 2 }
  ' Queue.tla > "$work/Queue.tla" || { echo "No line for $tag" >&2; exit 1; }
  ./check.sh mutant "$work/Queue.tla" "$cfg" >"$log" 2>&1 || rc=$?
  if [[ $rc != 12 ]] || ! grep -Eq "Error: Invariant ($5) is violated\." "$log"; then
    cat "$log" >&2
    echo "Unexpected result for $tag (exit $rc)" >&2
    exit 1
  fi
  printf '%-8s %-11s %s broken after %s steps\n' "$cfg" "$tag" \
    "$(sed -n 's/^Error: Invariant \(.*\) is violated\./\1/p' "$log")" \
    "$(($(grep -c '^State ' "$log") - 1))"
}

# The scripts _touch, _release, _delete, _reclaim and _push of RedisQueue.
mutant Control touch 'Same(i)' TRUE Guarded
mutant Control release 'Same(i)' TRUE Guarded
mutant Control delete 'Same(i)' TRUE Guarded
mutant Control reclaim 'attempts = report.a /\ Mine(report)' TRUE Guarded
mutant Control hold 'attempts = report.a /\ Mine(report)' TRUE Guarded
mutant Control push 'q = "gone"' TRUE Guarded

# The identity of a reservation, in the scripts and in the master's report;
# and the attempts beside it, which a worker of 1.32 changes alone.
mutant Control attempts ' /\ Mine(worker[i])' '' \
  'OwnerDeletes|OwnerReleases|OwnerExtends|SingleWinner'
mutant Control reclaim 'Mine(report)' TRUE OwnReport
mutant Mixed attempts 'attempts = worker[i].a' TRUE Guarded

# FailureRecord: the earlier record read before the question, its place taken
# in one step and by a record with an id of its own.
mutant Control order 'i \in Old' TRUE NoLoss
mutant Mixed step '"replace"' '"forget"' NoOtherLoss
mutant Control 'new row' 'Write(i)' \
  '(IF Ran(i) THEN Write(i) ELSE Go(i,"remove") /\ UNCHANGED table /\ Quiet)' NoLoss

# A refused removal: the record taken back, no other one, not on the last try,
# and nothing announced.
mutant Control 'own record' 'row = worker[i].n' FALSE Settled
mutant Control 'own record' 'row = worker[i].n' 'row # 0' NoLoss
mutant Mixed 'last try' '~Last(i)' TRUE NoOtherLoss
mutant Control refused '"takeBack"' '"failed"' Settled
mutant Control silent '"idle"' '"failed"' \
  'SingleFailure|NoFalseFailure|FailedIsOver'

# A removal without a reply: the worker asks again before it tells, and a job
# that is gone keeps its record.
mutant Lost lost '"again"]]' '"failed"]]' FailedIsOver
mutant Lost gone 'ELSE "failed"' 'ELSE "takeBack"' NoLoss
