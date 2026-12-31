#!/usr/bin/env bash
# mutan3.sh <list> <kind> <shard|base> <shards>: as mutan2.sh, for the changes that the nearest test files did not see: each is tried
# against whole folders, up to the first failure. Kinds: db, http, native, rest, mysql, redis.
set -u
ulimit -n 65536 2> /dev/null || ulimit -n "$(ulimit -Hn)"
case $2 in
  db) pick='$6 == "-" && $5 ~ /test.database/' ;;
  http) pick='$6 == "-" && $5 ~ /test.http/' ;;
  native) pick='$4 == "packages/daravel_native"' ;;
  rest) pick='$6 == "-" && $4 != "packages/daravel_native" && $5 !~ /test.(database|http)/' ;;
  *) pick="\$6 == \"$2\"" ;;
esac
L="$RUNNER_TEMP/list.tsv"
awk -F'\t' "$pick" "$1" > "$L"
echo "$(wc -l < "$L") changes of kind $2"
T() { (cd "$1" && timeout -k 5 "$3" dart test -r expanded --no-color $4 $2 2>&1 < /dev/null); }
if [ "$3" = base ]; then
  bad=0
  while IFS=$'\t' read -r pkg tests; do
    s=$SECONDS; out=$(T "$pkg" "$tests" 2400 "")
    echo "= $pkg $tests: $(printf '%s\n' "$out" | grep -aE "All tests|Some tests|No tests" | tail -n 1) [$((SECONDS - s)) s]"
    printf '%s\n' "$out" | grep -aE "\[E\]|Expected|Actual" | cut -c1-240 | head -40
    printf '%s' "$out" | grep -q "All tests passed" || bad=1
  done < <(cut -f4,5 "$L" | sort -u)
  exit $bad
fi
n=-1
while IFS=$'\t' read -r name file expr pkg tests env; do
  n=$((n + 1)); [ $((n % $4)) = "$3" ] || continue
  cp "$file" "$RUNNER_TEMP/orig"; perl -0pi -e "$expr" "$file"
  if cmp -s "$file" "$RUNNER_TEMP/orig"; then echo "= $name: NOT APPLIED"; continue; fi
  s=$SECONDS; out=$(T "$pkg" "$tests" 1800 --fail-fast); code=$?
  last=$(printf '%s\n' "$out" | grep -aE "All tests|Some tests|No tests" | tail -n 1 | cut -c1-80)
  if printf '%s' "$last" | grep -q "All tests passed"; then r="SURVIVED ($last)"
  elif printf '%s\n' "$out" | grep -q '\[E\]'; then r="caught by $(printf '%s\n' "$out" | grep -m1 '\[E\]' | sed 's/^[^:]*:[0-9]* [^:]*: //' | cut -c1-220)"
  elif [ $code = 124 ] || [ $code = 137 ]; then r="caught by the time limit"
  else r="NO RESULT ($code): $last $(printf '%s\n' "$out" | grep -iE 'error' | head -n 2 | cut -c1-200 | tr '\n' ' ')"; fi
  echo "= $name: $r [$((SECONDS - s)) s]"; cp "$RUNNER_TEMP/orig" "$file"
done < "$L"
