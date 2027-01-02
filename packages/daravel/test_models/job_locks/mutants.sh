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
  local at="$work/$((++count))" module=Overlap
  case $cfg in Unique*) module=Unique ;; esac
  sed "$4" "$module.tla" > "$at.tla"
  if cmp -s "$module.tla" "$at.tla"; then
    echo "Changes nothing: $name" | tee "$at.bad" >&2
    return
  fi
  while (($(jobs -rp | wc -l) >= 2)); do wait -n || true; done
  {
    MODULE="$at.tla" TLC_WORKERS=1 bash check.sh "$cfg" > "$at.log" 2>&1 || rc=$?
    if [[ $rc = 12 ]] && grep -Fq "Error: Invariant $property is violated." "$at.log" ||
      [[ $rc = 13 && $property = Frees ]]; then
      printf '%-9s %-8s broken: %s\n' "$cfg" "$property" "$name"
    else
      { tail -n 30 "$at.log"; echo "Not found ($cfg, exit $rc): $name"; } |
        tee "$at.bad" >&2
    fi
  } &
}

mutant 'a job gives back the lock of a later dispatch' UniqueOne Locked \
  's/t.own # 0 .. t.owner.t.own. = t.owner.d. THEN/t.own # 0 THEN/'
mutant 'a dispatch takes over the owner of the lock that was left' UniqueOne Locked \
  's/!.owner.d. = d,/!.owner[d] = s.owner[s.own],/'
mutant 'a push that failed keeps the lock' UniqueOne NoneLeft \
  "s/IN s' = Mishap(Release(u, d)) /IN s' = Mishap(u) /"
mutant 'and so does a lock whose answer was lost' UniqueOne NoneLeft \
  "s/IN s' = Mishap(Release(t, d)) /IN s' = Mishap(t) /"
mutant 'a rollback keeps the lock' UniqueOne NoneLeft \
  "/^RollsBack(d)/,/^\$/s/IN s' = Release(t, d) /IN s' = t /"
mutant 'a release that failed is not tried again' UniqueOne NoneLeft \
  's/!.left\[d\] = TRUE\]/!.left[d] = FALSE]/'
mutant 'a clear keeps the locks' UniqueOne NoneLeft \
  "/^Clear(d)/,/^\$/s/IF s.named\[d\] THEN Release(t, d) ELSE t/t/"
mutant 'a job that was cleared and is tried again keeps its lock' UniqueOne NoneLeft \
  "s/Idle(IF s.job\[d\] = \"gone\" .*named\[d\] THEN Release(t, d) ELSE t, w)/Idle(t, w)/"
mutant 'and so does one that is done' UniqueOne NoneLeft \
  '/^Done(w)/,/^$/s/THEN Release(t, t.has\[w\]) ELSE t, w)/THEN t ELSE t, w)/'
mutant 'a worker that lost the job gives its lock back' UniqueOne Locked \
  '/^Done(w)/,/^$/s/IF t.job\[t.has\[w\]\] = "gone" /IF TRUE /'
mutant 'nor does it ask, with the locks elsewhere' UniqueTwo Locked \
  's/THEN Go(t, w, "ask")/THEN Go(t, w, "free")/'
mutant 'and a worker removes a job that another has by now' UniqueTwo OneHolder \
  '/^Remove(w)/,/^$/s/IF Owns(s, w) THEN Removed(s, w) ELSE s/Removed(s, w)/'
mutant 'a job tried again after its failure names its old lock' UniqueOne Locked \
  's/, !.named\[d\] = FALSE\]/]/'
mutant 'a job gives back the lock of another try' Overlap Locked \
  's/^Release(t, w) == IF t.own = t.run\[w\]/Release(t, w) == IF t.own # 0/'
mutant 'a handler past its timeout gives its lock back' Overlap Locked \
  '/^TimedOut(w)/,/^$/s/Tell(Mishap(s), w, "wait")/Tell(Mishap(Release(s, w)), w, "wait")/'
mutant 'a job runs though the lock is taken' Overlap Alone \
  "s/s.own = 0 \/\\\\ s' = Begin(s, w)/s' = Begin(s, w)/"
mutant 'and so when the store does not answer' Overlap Alone \
  "s/s' = Idle(Tell(\[Mishap(s) EXCEPT !.own.*/s' = IF TRUE THEN Begin(Mishap(s), w) ELSE Idle(Tell([Mishap(s) EXCEPT !.own = IF isLeft \/\\\\ @ = 0/"
mutant 'a job that finds it taken is dropped' Overlap NotLost \
  's/IF s.drops THEN "dropped"/IF TRUE THEN "dropped"/'
mutant 'the queue does not hear of a job that has to wait' Overlap NotLost \
  "s/s.own # 0 \/\\\\ s' = Idle(Tell(s, w, .*/s.own # 0 \/\\\\ s' = Idle(s, w)/"
mutant 'a lock without an end' Live Frees \
  '/^Fair ==/,/^LiveSpec/s/\/\\ WF_s(Expires)//'
wait
! ls "$work"/*.bad > /dev/null 2>&1 || exit 1
echo "$count mutants, each found."
