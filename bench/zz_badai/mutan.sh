#!/usr/bin/env bash
# mutan.sh <list> <shard|base> <shards>: every change of the shard is applied, tested and taken back.
set -u
ulimit -n 65536 2> /dev/null || ulimit -n "$(ulimit -Hn)"
T() { (cd "$1" && timeout -k 5 300 dart test -r expanded --no-color -j 2 $2 2>&1 < /dev/null); }
if [ "$2" = base ]; then
  out=$(T packages/daravel "$(cut -f5 "$1" | tr ' ' '\n' | sort -u | tr '\n' ' ')"); printf '%s\n' "$out" | grep -aE "\[E\]|Expected|Actual|All tests passed|Some tests failed" | head -40
  printf '%s' "$out" | grep -q "All tests passed"; exit
fi
n=-1
while IFS=$'\t' read -r name file expr pkg tests env; do
  n=$((n + 1)); [ $((n % $3)) = "$2" ] || continue
  cp "$file" /tmp/orig; perl -0pi -e "$expr" "$file"
  if cmp -s "$file" /tmp/orig; then echo "= $name: NOT APPLIED"; continue; fi
  s=$SECONDS; out=$(T "$pkg" "$tests")
  if printf '%s' "$out" | grep -q "All tests passed"; then r=SURVIVED
  elif printf '%s' "$out" | grep -q "Some tests failed"; then r="caught ($(printf '%s\n' "$out" | grep -c '\[E\]')) $(printf '%s\n' "$out" | grep -m1 '\[E\]' | sed 's/^[^:]*:[0-9]* [^:]*: //' | cut -c1-150)"
  else r="NO RESULT: $(printf '%s\n' "$out" | grep -iE 'error' | head -n 2 | cut -c1-200)"; fi
  echo "= $name: $r [$((SECONDS - s)) s]"; cp /tmp/orig "$file"
done < "$1"
