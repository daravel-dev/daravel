#!/usr/bin/env bash
# mutan2.sh <list> <kind> <shard|base> <shards>: every change of the shard is applied, tested and taken back.
# Kinds: none (needs no server), native (the native package), pg, mysql, redis.
set -u
ulimit -n 65536 2> /dev/null || ulimit -n "$(ulimit -Hn)"
case $2 in
  none) pick='$6 == "-" && $4 != "packages/daravel_native"' ;;
  native) pick='$4 == "packages/daravel_native"' ;;
  *) pick="\$6 == \"$2\"" ;;
esac
L="$RUNNER_TEMP/list.tsv"
awk -F'\t' "$pick" "$1" > "$L"
echo "$(wc -l < "$L") changes of kind $2"
T() { (cd "$1" && timeout -k 5 "$3" dart test -r expanded --no-color -j 2 $2 2>&1 < /dev/null); }
if [ "$3" = base ]; then
  bad=0
  for pkg in $(cut -f4 "$L" | sort -u); do
    files=$(awk -F'\t' -v p="$pkg" '$4 == p {print $5}' "$L" | tr ' ' '\n' | sort -u | tr '\n' ' ')
    out=$(T "$pkg" "$files" 1500)
    echo "= $pkg: $(printf '%s\n' "$out" | grep -aE "All tests|Some tests|No tests" | tail -n 1)"
    printf '%s\n' "$out" | grep -aE "\[E\]|Expected|Actual|Skip:" | cut -c1-240 | head -40
    printf '%s' "$out" | grep -q "All tests passed" || bad=1
  done
  exit $bad
fi
n=-1
while IFS=$'\t' read -r name file expr pkg tests env; do
  n=$((n + 1)); [ $((n % $4)) = "$3" ] || continue
  cp "$file" "$RUNNER_TEMP/orig"; perl -0pi -e "$expr" "$file"
  if cmp -s "$file" "$RUNNER_TEMP/orig"; then echo "= $name: NOT APPLIED"; continue; fi
  s=$SECONDS; out=$(T "$pkg" "$tests" 300); code=$?
  last=$(printf '%s\n' "$out" | grep -aE "All tests|Some tests|No tests" | tail -n 1 | cut -c1-80)
  if printf '%s' "$last" | grep -q "All tests passed"; then r="SURVIVED ($last)"
  elif printf '%s' "$last" | grep -q "Some tests failed"; then r="caught ($(printf '%s\n' "$out" | grep -c '\[E\]')) $(printf '%s\n' "$out" | grep -m1 '\[E\]' | sed 's/^[^:]*:[0-9]* [^:]*: //' | cut -c1-150)"
  elif [ $code = 124 ] || [ $code = 137 ]; then r="caught by the time limit"
  else r="NO RESULT ($code): $last $(printf '%s\n' "$out" | grep -iE 'error' | head -n 2 | cut -c1-200 | tr '\n' ' ')"; fi
  echo "= $name: $r [$((SECONDS - s)) s]"; cp "$RUNNER_TEMP/orig" "$file"
done < "$L"
