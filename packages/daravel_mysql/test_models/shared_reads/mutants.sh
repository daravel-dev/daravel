#!/usr/bin/env bash
# mutants.sh: takes one guard after the other out of a copy of a slice. TLC
# must then find the property broken that is named with it, which is looked at
# alone; an error in the copy or a timeout does not count. JOBS (2) at a time.
# mutants.sh Kept: those of one configuration.
set -euo pipefail
cd -- "$(dirname -- "$0")"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

only=${1:-}
# mutant <configuration> <marked line> <text> <other text> <broken property>
mutant() {
  if [[ -n $only && $only != "$1" ]]; then return; fi
  while (($(jobs -rp | wc -l) >= ${JOBS:-2})); do wait -n; done
  one "$@" &
}
one() {
  local cfg=$1 tag=$2 rc=0 module=Shared work="$work/$1-$2-$5"
  [[ $cfg = Kept || $cfg = Limit ]] && module=$cfg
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
  MODULE="$work/$module.tla" ./check.sh "$cfg" "$5" >"$log" 2>&1 || rc=$?
  if [[ $rc = 12 ]] && grep -Fq "Error: Invariant $5 is violated." "$log"; then
    printf '%-6s %-8s %s broken after %s steps\n' "$cfg" "$tag" "$5" \
      "$(($(grep -c '^State ' "$log") - 1))"
  # Releases of TLC differ in whether they name a temporal property.
  elif [[ $rc = 13 && $cfg = Live ]]; then
    printf '%-6s %-8s %s broken\n' "$cfg" "$tag" "$5"
  else
    cat "$log" >&2
    echo "Unexpected result for $tag (exit $rc)" >&2
    exit 1
  fi
}

# Whose answer it is, and how often it is told.
mutant Three ping 'a[1] # P' FALSE OwnRows
mutant One once 't.r[i].st = "told"' FALSE ToldOnce
mutant One joins 't.r[j].st = "told"' FALSE ToldOnce
mutant One error '{"killed", "error"}' '{"error"}' NoForeignStop
mutant One place 'n > t.c[k].from' 'n > t.c[k].from + 1' NoForeignStop

# What a server that stops a read without an error said of it.
mutant One cut '~AreTold(t, k)' FALSE NothingCut
mutant One count 't.c[k].kills' 1 NothingCut
mutant One first 't.c[k].kills = 0' TRUE NothingCut

# What is not sent any more.
mutant One gone 's.r[i].gone' FALSE NoStaleSend
mutant One mate '~s.r[j].gone' TRUE NoStaleSend
mutant One left 't.r[i].st = "again"' TRUE NoStaleSend
mutant One over 's.r[s.c[k].by].st = "queue"' TRUE NoStaleSend

# The KILL, and who has the connection next.
mutant One wait 't.c[k].kill # "-"' FALSE NextUserSafe
mutant One may 't.c[k].may' FALSE NextUserSafe
mutant One lost '!.c[k].may = TRUE' '!.c[k].may = @' NextUserSafe
mutant One wait 't.c[k].kill # "-"' FALSE BackOnce
mutant One under 't.c[k].mode # "batch"' TRUE NothingUnread
mutant One settling '~s.c[k].asks' TRUE EndsOnce
mutant One opening 't.c[k].st = "opening"' FALSE AtMost
mutant Two opening 't.c[k].st = "opening"' FALSE AtMost

# When the server says nothing any more.
mutant Live time '{"sent","again"}' '{"again"}' Heard
mutant Live grace TRUE FALSE ComesBack

# Statements that are kept.
mutant Kept since 'b.at' now NotClosed
mutant Kept room 'half + 1' 1 OwnNumber
mutant Kept age 'at - e.since >= Minute' FALSE WithinAMinute
mutant Kept cap 'Len(line) > Cap' FALSE Few
mutant Kept leak 'closes \o IdsOf(SubSeq(all, 1, out))' closes NoneLeft
mutant Kept front ', closes)' ', <<>>)' NoneLeft
mutant Kept alter 'closes \o IdsOf(cache)' closes NoneLeft
mutant Kept anew 'Rest(text)' cache Once

# The server's own limit. That a FLUSH STATUS hides a hit is known.
mutant Limit all 's.b.now >= Near' FALSE LimitTold
mutant Limit none 'Nothing(t.b.got[n].a)' FALSE LimitTold
mutant Limit before 'THEN None' 'THEN 0' LimitTold
mutant Limit more 'Told(t.b)' 'Told(t.b) + 1' LimitTold
mutant Limit more 'more > Told(t.b)' TRUE NotAgain
mutant Limit flush FALSE TRUE LimitTold
mutant Limit flush FALSE TRUE NeverMore
while [[ -n $(jobs -p) ]]; do wait -n; done
