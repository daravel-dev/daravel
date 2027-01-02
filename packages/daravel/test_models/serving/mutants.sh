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
  sed "$4" Serving.tla > "$at.tla"
  if cmp -s Serving.tla "$at.tla"; then
    echo "Changes nothing: $name" | tee "$at.bad" >&2
    return
  fi
  while (($(jobs -rp | wc -l) >= 2)); do wait -n || true; done
  {
    MODULE="$at.tla" TLC_WORKERS=1 bash check.sh "$cfg" > "$at.log" 2>&1 || rc=$?
    if [[ $rc = 12 ]] && grep -Fq "Error: Invariant $property is violated." "$at.log" ||
      [[ $rc = 13 && $property = Stops ]]; then
      printf '%-5s %-8s broken: %s\n' "$cfg" "$property" "$name"
    else
      { tail -n 30 "$at.log"; echo "Not found ($cfg, exit $rc): $name"; } |
        tee "$at.bad" >&2
    fi
  } &
}

mutant 'a place that comes too late is not given back' Gate Counts \
  's/= Leave(\[s EXCEPT !.at\[r\] = "no"\], r)/= [s EXCEPT !.at[r] = "no"]/'
mutant 'a place that is given back is not given on' Gate Taken \
  's/ELSE NextIn(\[t EXCEPT !.running = @ - 1\])/ELSE [t EXCEPT !.running = @ - 1]/'
mutant 'no turn is planned after one that failed' Line TurnDue \
  "s/s' = Then(LetGo(t, r))/s' = [LetGo(t, r) EXCEPT !.turn = FALSE]/"
mutant 'nor after a refusal that could not be told' Line TurnDue \
  "s/s' = Then(LetGo(s, r))/s' = [Then(LetGo(s, r)) EXCEPT !.tells = FALSE]/"
mutant 'one that failed keeps its connection' Line NoneLeft \
  's/^LetGo(t, r) == .*/LetGo(t, r) == [Mishap(t) EXCEPT !.at[r] = "gone"]/'
mutant 'all are told before the close, and told again' Line OneEnd \
  's/!.closed = TRUE, !.untold = <<>>,/!.closed = TRUE,/'
mutant 'none are told before the close' Line InTime \
  's/IF @\[r\] = "untold" THEN "told" ELSE @\[r\]/@[r]/; s/!.closed = TRUE, !.untold = <<>>,/!.closed = TRUE,/'
mutant 'the close does not wait for a refusal under way' Line InTime \
  's/s.idle = "done" .*(s.engine = "io".*/s.idle = "done"/'
mutant 'the stop does not hear of the last in line' Line Waited \
  's/Then(u) == LookIdle(\(.*\))$/Then(u) == \1/'
mutant 'nor of the last in flight' Line Waited \
  "s/s' = LookIdle(Done(\(.*\), r))/s' = Done(\1, r)/"
mutant 'the stop is over with the last in flight, whoever is in line' Line InTime \
  's/IF t.inFlight = 0 .* t.line = <<>> .* t.idle/IF t.inFlight = 0 \/\\ t.idle/'
mutant 'nobody is seen in line as the wait begins' Line InTime \
  's/IF s.inFlight > 0 .*/IF s.inFlight > 0/'
mutant 'a handler begins after the end' Gate Shut \
  's/"woken" .* ~Over(s) .* s. = Start/"woken" \/\\ s'"'"' = Start/'
mutant 'who comes late is let in' Line Shut \
  's/~Full(s) .* ~s.late .* now/~Full(s) \/\\ now/'
mutant 'half of the time counts only if somebody waited as accepting ended' Line Warned \
  's/!.half = TRUE/!.half = waits/'
mutant 'half of the time is not known before the grace is over' Line Warned \
  "s/!.half = TRUE/!.half = FALSE/; s/THEN \[s EXCEPT !.phase = \"closing\"\]/THEN [s EXCEPT !.phase = \"closing\", !.half = TRUE]/"
mutant 'whether somebody waited is asked only as the grace ends' Line Each \
  's/THEN \[s EXCEPT !.phase = "closing"\]/THEN [s EXCEPT !.phase = "closing", !.rest = @ \\\/ s.line # <<>>]/'
mutant 'one refusal is the first of all in the grace of a transport' Line Each \
  's/!.waited = waits, !.rest = waits/!.waited = waits, !.rest = waits \\\/ ~io/'
mutant 'a health probe is refused where it is full' Probe Spared \
  's/~Over(s) .* ~Exempt(s, r) .* s.line = <<>>$/~Over(s) \/\\ s.line = <<>>/'
mutant 'a health probe waits for a handler' Probe Spared \
  's/^Gated(t, r) == .*/Gated(t, r) == t.places > 0/'
mutant 'who comes is begun before those in line' Line Order \
  's/~Exempt(s, r) .* s.line = <<>>$/~Exempt(s, r)/'
mutant 'one of the line is begun where it is full' Line Bounds \
  's/~(Over(t) .* t.late .* Full(t))$/~(Over(t) \\\/ t.late)/'
mutant 'a stop with force leaves the first one waiting' Line AtOnce \
  's/IF @ = "wait" THEN "done" ELSE @\]$/@]/'
mutant 'a stop that has ended begins again' Line Once \
  "/^Stop ==/,/s' =/s/s.phase = \"open\"/s.phase \\\\in {\"open\",\"ended\"}/"
mutant 'the end leaves those in line for a handler there' Gate Emptied \
  's/!.dones = @ + 1, !.gate = <<>>,/!.dones = @ + 1,/'
mutant 'the end leaves connections open' Line NoneLeft \
  "s/s' = \[CutAll(s) EXCEPT/s' = [s EXCEPT/"
mutant 'a higher limit begins nobody' Auto Taken \
  "s/s' = NextIn(\[s EXCEPT !.limit = n\])/s' = [s EXCEPT !.limit = n]/"
mutant 'who steps aside does not count for the most' Auto Bounds \
  's/t.running + t.aside >= t.most/t.running >= t.most/'
mutant 'the end of the time ends nothing' Live Stops \
  's/s.over .* s.failed .* (s.forced/s.failed \\\/ (s.forced/'
wait
! ls "$work"/*.bad > /dev/null 2>&1 || exit 1
echo "$count mutants, each found."
