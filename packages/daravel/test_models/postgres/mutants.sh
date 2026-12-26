#!/usr/bin/env bash
# mutants.sh: takes one guard after the other out of a copy of a slice. TLC
# must then find the property that the guard is there for broken; an error in
# the copy, a timeout or another property does not count. JOBS (2) at a time.
# mutants.sh Reads: those of one configuration.
set -euo pipefail
cd -- "$(dirname -- "$0")"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

only=${1:-}
for cfg in *.cfg; do
  [[ $cfg = *Trace.cfg || -n $only && $cfg != "$only.cfg" ]] && continue
  log="$work/${cfg%.cfg}"
  ./check.sh "${cfg%.cfg}" >"$log" 2>&1 || { cat "$log"; exit 1; }
  grep -Fq 'Model checking completed. No error has been found.' "$log"
  printf '%-8s passed: %s\n' "${cfg%.cfg}" \
    "$(grep -E '^[0-9]+ states generated' "$log")"
done

# mutant <configuration> <marked line> <text> <other text> <broken property>
mutant() {
  if [[ -n $only && $only != "$1" ]]; then return; fi
  while (($(jobs -rp | wc -l) >= ${JOBS:-2})); do wait -n; done
  one "$@" &
}
one() {
  local cfg=$1 tag=$2 rc=0 module=$1 work="$work/$1-$2"
  local log="$work/log"
  mkdir -- "$work"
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
  ' "$module.tla" > "$work/$module.tla" || { echo "No line for $tag" >&2; exit 1; }
  MODULE="$work/$module.tla" ./check.sh "$cfg" >"$log" 2>&1 || rc=$?
  if [[ $rc = 12 ]] && grep -Eq "Error: Invariant ($5) is violated\." "$log"; then
    printf '%-8s %-11s %s broken after %s steps\n' "$cfg" "$tag" \
      "$(sed -n 's/^Error: Invariant \(.*\) is violated\./\1/p' "$log")" \
      "$(($(grep -c '^State ' "$log") - 1))"
  # Releases of TLC differ in whether they name a temporal property; each
  # configuration that has one of these has no other that can break so.
  elif [[ $rc = 13 && $5 = temporal ]]; then
    printf '%-8s %-11s a temporal property broken\n' "$cfg" "$tag"
  else
    cat "$log" >&2
    echo "Unexpected result for $tag (exit $rc)" >&2
    exit 1
  fi
}

# What is sent, and what is told when no answer comes.
mutant Recovery gone 'c.withdrawn' FALSE NoStaleSend
mutant Recovery time '~c.late' TRUE NoStaleSend
mutant Recovery paid '~c.paid' TRUE 'Once|RunsOnce'
mutant Recovery bound '~c.bound' TRUE RunsOnce
mutant Recovery forgotten 'c.front = "kept"' TRUE FewSends
mutant Recovery word '~c.tag' TRUE NothingSaved
mutant Recovery uncertain '"UnknownWrite"' '"unreachable"' NothingSaved
mutant Recovery detach '"UnknownCommit"' '"aborted"' NothingSaved
mutant Recovery own '"UnknownWrite"' '"aborted"' NothingSaved
mutant Recovery unsent '"aborted"' '"UnknownCommit"' DoubtSent
mutant Recovery tag '{"COMMIT"}' '{"COMMIT","ROLLBACK"}' SuccessSaved
mutant Recovery replay 'c.retry' 'c.retry \/ c.result = "UnknownCommit"' 'Once|SuccessSaved|NothingSaved'
mutant Recovery watchdog '(~Cancellable \/ c.asked)' '~Cancellable' temporal

# The transaction.
mutant Recovery child 'c.left = "parent"' FALSE NoPoisonCommit
mutant Recovery poison TRUE FALSE NoPoisonCommit
mutant Recovery alone TRUE FALSE 'NothingAlone|NothingSaved'
mutant Recovery drain FALSE TRUE Drain

# The cancel, and who has the connection next.
mutant Recovery blocked '~(c.spent /\ Underway)' TRUE CancelIsolation
mutant Recovery identity 'c.pc = "wait" /\ k.mine' TRUE CancelIsolation
mutant Recovery cool Underway FALSE CancelIsolation
mutant Recovery spent 'c.spent' FALSE CancelIsolation
mutant Recovery channel 'k.at = "passed"' TRUE CancelIsolation
mutant Recovery idle 's.open' FALSE CleanLease
mutant Recovery reset 's.dirty' FALSE CleanLease

# Reads that share a connection.
mutant Reads spent 'TRUE' 'FALSE' NextUserSafe
mutant Reads runs 'r[i].runs >= most' TRUE NoForeignCancel
mutant Reads may 'x.under > 0' FALSE NoForeignCancel
mutant Reads time '~r[i].late' TRUE NoStaleSend
mutant Reads place FALSE TRUE OwnRows
mutant Reads quiet 'line = <<>>' TRUE OwnRows

# Statements that are kept.
mutant Kept age 'now - since >= Minute' FALSE WithinAMinute
mutant Kept first isFirst FALSE WithinAMinute
mutant Kept steady 'tx.began = None' TRUE Steady
mutant Kept alter Forgotten kept OwnAtOnce
mutant Kept elsewhere Forgotten kept OwnAtOnce
mutant Kept commit Forgotten kept OwnAtOnce
mutant Kept rollback Forgotten kept OwnAtOnce
while [[ -n $(jobs -p) ]]; do wait -n; done
