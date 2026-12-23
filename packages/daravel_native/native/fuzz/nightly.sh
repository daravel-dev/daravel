#!/usr/bin/env bash
# nightly.sh <seconds> <target>: run.sh on the corpus of the nights before,
# in corpus/<target>, which it leaves smaller for the next one: only inputs
# that reach something of their own (.github/workflows/native-fuzz.yml).
#
# The logs and artifacts of a public repository are public, and an input
# that stops the core stops every server on it. So once the fuzzer runs,
# nothing it writes is shown when it fails: a finding is announced by its
# kind only, and the input and the log go into report/<target>.cms, which
# the owner of the key of report-to.crt can read (native/RELEASING.md).
# Without that certificate they are not kept.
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

# On its own: what the compiler says is no secret.
./run.sh build

# The inputs that failed; libFuzzer also writes down merely slow ones.
inputs() { find artifacts -type f -regex "artifacts/$target-\(crash\|leak\|oom\|timeout\)-.*"; }

# failed <what> <log>: encrypts what there is, says <what>, and ends.
failed() {
  local where files
  if [ -f report-to.crt ]; then
    mkdir -p report
    cp "$2" "artifacts/$target.log"
    files="artifacts/$target.log $(inputs)"
    # shellcheck disable=SC2086 # one file a word; the names have no spaces
    tar cz $files |
      openssl cms -encrypt -binary -aes-256-cbc -outform DER -out "report/$target.cms" report-to.crt
    where="The log, and the input if there is one, are in the artifact of this run, for the owner of the key (native/RELEASING.md)."
  else
    where="There is no native/fuzz/report-to.crt, so nothing was kept: run native/fuzz/run.sh on a machine of your own."
  fi
  echo "::error title=Fuzzing $target::$1 Take it for a security problem until it is known to be none. $where"
  exit 1
}

if ! ./run.sh "$seconds" "$target" > "$work/log" 2>&1; then
  found=$(inputs)
  # shellcheck disable=SC2001 # more than a substitution can do
  kind=$(sed "s#^artifacts/$target-\([a-z]*\)-.*#\1#" <<< "$found" | sort -u | paste -sd, -)
  if [ -n "$found" ]; then
    failed "It found a $kind." "$work/log"
  fi
  failed "It ended with an error and left no input." "$work/log"
fi
grep -E '^(stat::|Done )' "$work/log"

host=$(rustc -vV | sed -n 's/^host: //p')
mkdir "$work/corpus"
"${CARGO_TARGET_DIR:-target}/$host/release/$target" -merge=1 -max_len=8192 \
  -artifact_prefix="artifacts/$target-" "$work/corpus" "corpus/$target" > "$work/merge" 2>&1 ||
  failed "Its corpus could not be made smaller." "$work/merge"
# An input that fails here is skipped, and the merge goes on without it.
if [ -n "$(inputs)" ]; then
  failed "An input of its corpus fails now and then." "$work/merge"
fi
rm -rf "corpus/$target"
mv "$work/corpus" "corpus/$target"
echo "$target: keeps $(find "corpus/$target" -type f | wc -l) inputs"
