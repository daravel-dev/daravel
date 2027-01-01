#!/usr/bin/env bash
# mutants.sh: puts one mistake after the other into a copy of the model. TLC must
# then find the property broken that is there for it; an error in the copy, a
# timeout or another property does not count. Two at a time, one worker
# each.
set -euo pipefail
cd -- "$(dirname -- "$0")"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
count=0

# mutant <what it stands for> <configuration> <broken property> <what sed does>
mutant() {
  local name=$1 cfg=$2 property=$3 rc=0
  local at="$work/$((++count))"
  sed "$4" Idempotent.tla > "$at.tla"
  if cmp -s Idempotent.tla "$at.tla"; then
    echo "Changes nothing: $name" | tee "$at.bad" >&2
    return
  fi
  while (($(jobs -rp | wc -l) >= 2)); do wait -n || true; done
  {
    MODULE="$at.tla" TLC_WORKERS=1 bash check.sh "$cfg" > "$at.log" 2>&1 || rc=$?
    if [[ $rc = 12 ]] && grep -Fq "Error: Invariant $property is violated." "$at.log" ||
      [[ $rc = 13 && $property = Frees ]]; then
      printf '%-7s %-8s broken: %s\n' "$cfg" "$property" "$name"
    else
      { tail -n 30 "$at.log"; echo "Not found ($cfg, exit $rc): $name"; } |
        tee "$at.bad" >&2
    fi
  } &
}

mutant 'no look under the lock' Fails Once \
  '/^Again(r)/,/^$/s/IF Known(s, r) THEN Replay(s, r, "free")/IF FALSE THEN s/'
mutant 'a look that failed is taken for no record' Fails Once \
  '/^Again(r)/,/^$/s/Later(Mishap(s), r, "free")/Go(Mishap(s), r, "check")/'
mutant 'the lock is not asked for after a slow look' Fails Guarded \
  "s/Mine(s, r) \/\\\\ s' = Begin(s, r)/s' = Begin(s, r)/"
mutant 'a request lets go of the lock of another' Fails Guarded \
  '/^Release(t, r)/,/^$/s/IF t.own\[k\] = r THEN/IF TRUE THEN/'
mutant 'nobody extends the lock' Fails Guarded \
  's/!.heart\[r\] = "on", !.at/!.heart[r] = "off", !.at/'
mutant 'one turn of the extension that failed is its end' Fails Guarded \
  's/^Fatal == {}/Fatal == {"failed"}/'
mutant 'and so is a no that comes when a later turn has asked' Fails Guarded \
  's/^Fatal == {}/Fatal == {"late"}/'
mutant 'the time of the handler counts for the extension while the answer waits' Fails Guarded \
  '/^GiveUp(r)/,/^$/s/\[Lose(.*\]$/[s EXCEPT !.heart[r] = "off"]/'
mutant 'nor does it go on after a handler that took longer' Fails Guarded \
  's/IF @ = "long" \/\\ Mine(s, r) THEN "on" ELSE @/@/'
mutant 'the key is given back before the answer is kept' Fails Guarded \
  's/ELSE \[Go(s, r, "add")/ELSE [Go(Freed(s, Id(s, r), ""), r, "add")/'
mutant 'an answer that cannot be kept leaves no record' Fails Guarded \
  's/ELSE \[Go(s, r, "add")/ELSE [Go(Say(s, r, "own"), r, IF a = "bare" THEN "free" ELSE "add")/'
mutant 'a write that failed gives the key back' Fails Guarded \
  's/^Retry(t, r) == .*/Retry(t, r) == Go(Say(t, r, "own"), r, "free")/'
mutant 'the last answer is kept, not the first' Fails Same \
  '/^Add(r)/,/^$/s/IF Adds(s, r) THEN/IF TRUE THEN/'
mutant 'who has run does not get its answer' Fails Told \
  '/^Kept(t, r)/,/^$/s/Go(Say(t, r, "own"), r, "free")/Go(t, r, "free")/'
mutant 'a refusal under the lock keeps the lock' Fails Stops \
  '/^Again(r)/,/^$/s/Later(Mishap(s), r, "free")/Later(Mishap(s), r, "end")/'
mutant 'and so does a cancelled request' Fails Stops \
  '/^Cancel(r)/,/^$/s/r, "free")/r, "end")/'
mutant 'another body gets the answer' Others Own \
  's/IF t.body\[q\] # t.body\[r\] THEN Say/IF FALSE THEN Say/'
mutant 'the user is not in the name of the record' Others Own \
  's/^Id(t, r) == .*/Id(t, r) == 1/'
mutant 'a damaged record is taken for none' Damage Once \
  's/THEN Go(s, r, "mark")/THEN Go(s, r, "check")/'
mutant 'and so is one that add did not replace' Damage Once \
  '/^Mark(r)/,/^$/s/ELSE Go(s, r, "third")/ELSE Go(s, r, "check")/'
mutant 'a handler that never ends keeps its key' Live Frees \
  's/ \/\\ "long" \\in Kinds$/ \/\\ FALSE/'
wait
! ls "$work"/*.bad > /dev/null 2>&1 || exit 1
echo "$count mutants, each found."
