#!/usr/bin/env bash
# nightly.sh <seconds> <target>: run.sh on the corpus of the nights before,
# in corpus/<target>, which it leaves smaller for the next one: only inputs
# that reach something of their own (.github/workflows/native-fuzz.yml).
#
# The logs and artifacts of a public repository are public, and an input
# that stops the core stops every server on it. So a finding is announced
# by its kind only; the input and the log go into report/<target>.cms,
# which the owner of the key of report-to.crt can read
# (native/RELEASING.md). Without that certificate they are not kept.
set -euo pipefail
cd "$(dirname "$0")"
seconds=${1:?usage: nightly.sh <seconds> <target>}
target=${2:?usage: nightly.sh <seconds> <target>}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
python3 -I seeds.py "$work/seeds"
mkdir -p "corpus/$target" artifacts
cp -r "$work/seeds/$target/." "corpus/$target/"
echo "$target: starts with $(find "corpus/$target" -type f | wc -l) inputs"

if ./run.sh "$seconds" "$target" > "$work/log" 2>&1; then
  grep -E '^(stat::|Done )' "$work/log"
  host=$(rustc -vV | sed -n 's/^host: //p')
  mkdir "$work/corpus"
  "${CARGO_TARGET_DIR:-target}/$host/release/$target" -merge=1 -max_len=8192 \
    "$work/corpus" "corpus/$target" > "$work/merge" 2>&1 ||
    { tail -n 20 "$work/merge"; exit 1; }
  rm -rf "corpus/$target"
  mv "$work/corpus" "corpus/$target"
  echo "$target: keeps $(find "corpus/$target" -type f | wc -l) inputs"
  exit 0
fi

found=$(find artifacts -name "$target-*" -type f)
if [ -z "$found" ]; then
  # Nothing was found: it did not build, or the runner failed it.
  tail -n 60 "$work/log"
  exit 1
fi
# shellcheck disable=SC2001 # more than a substitution can do
kind=$(sed "s#^artifacts/$target-\([a-z]*\)-.*#\1#" <<< "$found" | sort -u | paste -sd, -)
if [ -f report-to.crt ]; then
  mkdir -p report
  cp "$work/log" "artifacts/$target.log"
  # shellcheck disable=SC2086 # one file a word; libFuzzer names have no spaces
  tar cz $found "artifacts/$target.log" |
    openssl cms -encrypt -binary -aes-256-cbc -outform DER -out "report/$target.cms" report-to.crt
  where="The input and the log are in the artifact of this run, for the owner of the key (native/RELEASING.md)."
else
  where="There is no native/fuzz/report-to.crt, so the input was not kept: run native/fuzz/run.sh on a machine of your own."
fi
echo "::error title=Fuzzing found a $kind in $target::Take it for a security problem until it is known to be none. $where"
exit 1
