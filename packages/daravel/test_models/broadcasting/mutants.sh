#!/usr/bin/env bash
# Takes one guard out of a copy of a model and requires that TLC finds it, by
# the property named. Any other failure, a time-out or an error of syntax does
# not count. check.sh has to pass first.
set -euo pipefail
cd -- "$(dirname -- "$0")"
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT

# mutant <configuration> <module> <guard> <expression> <in its place> <property>
mutant() {
  local cfg=$1 module=$2 guard=$3 from=$4 to=$5 property=$6 rc=0
  local dir="$work/$cfg-$guard"
  mkdir -- "$dir"
  # The one line that is marked with the guard.
  FROM=$from TO=$to MARKER="\\* ${guard//_/ } guard" awk '
    index($0, ENVIRON["MARKER"]) {
      pos = index($0, ENVIRON["FROM"])
      if (!pos) exit 2
      $0 = substr($0, 1, pos-1) ENVIRON["TO"] substr($0, pos+length(ENVIRON["FROM"]))
      count++
    }
    { print }
    END { if (count != 1) exit 2 }
  ' "$module.tla" > "$dir/$module.tla" ||
    { echo "$cfg $guard: no such guard" > "$dir/failed"; return; }
  ./check.sh mutant "$cfg" "$dir/$module.tla" > "$dir/log" 2>&1 || rc=$?
  if { [[ $rc = 12 ]] && grep -Fq "Error: Invariant $property is violated" "$dir/log"; } ||
     { [[ $rc = 13 ]] && grep -Fq "Error: Temporal propert" "$dir/log"; }; then
    echo "$cfg without \"${guard//_/ }\": $property, after $(($(grep -c '^State ' "$dir/log") - 1)) steps" > "$dir/found"
  else
    { cat "$dir/log"; echo "$cfg $guard: unexpected, exit $rc"; } > "$dir/failed"
  fi
}

list="
Presence|Presence|fresh|~x.view|TRUE|Fresh
Presence|Presence|last|x.rows = {}|TRUE|LastOnly
Relay|Relay|origin|i \\in Remote|TRUE|RemoteOnly
Relay|Relay|cursor|i > high|TRUE|AtMostOnce
SQL|Lease|silence|x.hb = Silent|TRUE|Unharmed
SQL|Lease|unchanged|x.ver = x.s[i]|TRUE|Unharmed
SQL|Lease|name|FALSE|TRUE|Replacement
SQL|Lease|row|TRUE|FALSE|Living
SQL|Lease|left|~x.mem|FALSE|Left
SQL|Lease|losses|x.losses = x.jl|TRUE|Living
SQL|Lease|memory|FALSE|TRUE|Left
SQL|Lease|mute|x.hb >= Mute|FALSE|Living
SQL|Lease|all|x.restores = 1|FALSE|Living
SQL|Lease|returning|x.a \\notin {\"put\",\"check\"}|TRUE|Living
SQL|Lease|again|x.restores > 0|FALSE|Living
SQL|Lease|told|~same|FALSE|Living
SQLFound|Lease|orphan|x.old = 6|FALSE|Found
Redis|Lease|expiry|~x.had|FALSE|Living
Redis|Lease|heartbeat|x.hb = Silent|TRUE|Unharmed
Redis|Lease|all|x.restores = 1|FALSE|Living
Redis|Lease|returning|x.a \\notin {\"put\",\"check\"}|TRUE|Living
Redis|Lease|again|x.restores > 0|FALSE|Living
Redis|Lease|told|~same|FALSE|Living
Listing|Listing|order|\"row\" \\notin join|TRUE|Listed
Cluster|Lease|entry|x.row = x.s[i]|TRUE|Living
RedisFound|Lease|look|x.hb = Silent|TRUE|Found
RedisFound|Lease|recheck|x.hb = Silent|TRUE|Found
RedisFound|Lease|key|x.hb < Silent|TRUE|Found
RedisFound|Lease|list|Together|FALSE|Found
ClusterFound|Lease|lease|x.quiet < Silent|TRUE|Found
Rounds|Reconcile|touched|~x.touched[i]|TRUE|Forward
Rounds|Reconcile|captured|x.w = \"on\"|TRUE|Forward
Rounds|Reconcile|same|x.cap[i] = x.sub|x.cap[i] # 0|Forward
Rounds|Reconcile|alone|\\A j \\in R : x.r[j] = \"idle\"|TRUE|Forward
Rounds|Reconcile|silent|~g.m|TRUE|Patient
Losses|Reconcile|own|x.own|TRUE|Patient
Losses|Reconcile|wary|~x.wary|TRUE|Patient
Scripts|Reconcile|early|x.w \\in {\"asked\",\"answered\"}|FALSE|Exact
Scripts|Reconcile|ready|~x.away|TRUE|Exact
Scripts|Reconcile|echo|~f.b /\\ ~x.away|FALSE|Exact
ListingCluster|Listing|look|row|FALSE|Joined
Presence|Presence|retry|FALSE|TRUE|Removed
Relay|Relay|front|0|MinId(ids)|Startup
Relay|Relay|last_look|{}|{g \\in gaps : Old(g)}|Window
Relay|Relay|mark|i \\in mark|TRUE|Kept
"
while IFS='|' read -r cfg module guard from to property; do
  [[ -n $cfg ]] || continue
  while (( $(jobs -rp | wc -l) >= ${TLC_WORKERS:-4} )); do wait -n || true; done
  mutant "$cfg" "$module" "$guard" "$from" "$to" "$property" &
done <<< "$list"
wait
if compgen -G "$work/*/failed" > /dev/null; then
  cat "$work"/*/failed >&2
  exit 1
fi
cat "$work"/*/found
echo "$(cat "$work"/*/found | wc -l) of $(grep -c '|' <<< "$list") found"
