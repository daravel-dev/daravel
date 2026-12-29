#!/usr/bin/env bash
# mutants.sh: takes one guard after the other out of a copy of a slice. TLC
# must then find the property that the guard is there for broken; an error in
# the copy, a timeout or another property does not count.
set -euo pipefail
cd -- "$(dirname -- "$0")"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

for cfg in *.cfg; do
  log="$work/${cfg%.cfg}"
  ./check.sh "${cfg%.cfg}" >"$log" 2>&1 || { cat "$log"; exit 1; }
  grep -Fq 'Model checking completed. No error has been found.' "$log"
  printf '%-8s passed: %s\n' "${cfg%.cfg}" \
    "$(grep -E '^[0-9]+ states generated' "$log")"
done

# mutant <configuration> <marked line> <text> <other text> <broken property>
mutant() {
  local cfg=$1 tag=$2 log="$work/log" rc=0 module=$1
  case $cfg in Window | Clear) module=Quota ;; esac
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

# A lease and its window (ProcessRateLimitStore, MemoryRateLimitStore).
mutant Window answer 't < a.endAt' TRUE 'Answer|WindowCap'
mutant Window window 'Min(t+2, a.endAt)' 't+2' 'Held|WindowCap'
mutant Window lease 't < a.due' TRUE 'Held|LocalTTL|WindowCap'
mutant Window generation 'a.gen = gen' TRUE 'OwnRefund|Book'
mutant Clear generation 'a.gen = gen' 'a.endAt = reset' 'OwnRefund|Book'
mutant Clear flight 'w[2].phase \in {"held","reply"}' FALSE OwnClear

# One deadline for a call, and nothing done after it.
mutant Direct deadline 't < 1' 't <= 3' NothingLate
mutant Timing sweep FALSE TRUE AtUse
mutant Timing 'one clock' TRUE FALSE OneDeadline
mutant Timing deadline 't >= stamp' 't > stamp' OneDeadline
mutant Locks deadline 't < 2' TRUE NothingLate
mutant Locks answer 't < ttl' TRUE 'AcquireStale|RefreshStale'
mutant Locks undo 'op = "acquire"' FALSE Compensated
mutant Order deadline 'Tail(q)' q LateWrite
mutant Cleanup write 't >= ends' FALSE temporal

# Priorities, the calls put off, and the share of the bulk calls.
mutant Order flush '== C' '== N' FlushFirst
mutant Order normal 'normal # <<>>' FALSE NormalFIFO
mutant Order bulk 'bulk # <<>>' FALSE BulkFIFO
mutant Drain share 1 0 temporal
mutant Bulk window 'credit < 2' TRUE 'Credits|PortBound'
mutant Bulk pending 'i \in pending' TRUE 'Credits|PortBound'
mutant Bulk credit TRUE FALSE PortBound

# The end of a worker, and of the server.
mutant Cleanup queued Tagged FALSE Purged
mutant Cleanup exit 'pc # "port"' TRUE Purged
mutant Cleanup boot TRUE '(path # "boot")' Purged
mutant Ready exit 'old = "none"' TRUE Generation
mutant Stop paused 'stage = "run"' TRUE NoResume
mutant Stop exit 'slow' TRUE DoneEmpty
mutant Stop queue "queued' = FALSE" "queued' = queued" NoLateWrite
