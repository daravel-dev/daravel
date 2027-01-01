#!/usr/bin/env bash
# Runs the test files that tool/ci/shard_tests.dart gives this shard of CI
# (DARAVEL_CI_SHARD of DARAVEL_CI_SHARDS), from the root of the repository:
#
#   tool/ci/run_tests.sh [--socket] [<package>...]
#
# The arguments go to that tool. Every package runs, so that one red run names
# them all. DARAVEL_CI_AT_ONCE is the number of test files that run at once,
# where the dart_test.yaml of a package does not say it; without it, half of
# the processors. The bash of macOS is 3.2.
set -euo pipefail

list="$RUNNER_TEMP/tests.tsv"
log="$RUNNER_TEMP/test.log"
dart tool/ci/shard_tests.dart --shard="$DARAVEL_CI_SHARD" --of="$DARAVEL_CI_SHARDS" "$@" > "$list"

run_package() {
  local files at_once=""
  if [ -n "${DARAVEL_CI_AT_ONCE:-}" ] && ! grep -qs '^concurrency:' "$1/dart_test.yaml"; then
    at_once="--concurrency=$DARAVEL_CI_AT_ONCE"
  fi
  files=$(awk -F '\t' -v package="$1" '$1 == package { print $2 }' "$list")
  echo "== $1 (shard $DARAVEL_CI_SHARD of $DARAVEL_CI_SHARDS, $(echo "$files" | wc -l) files)"
  # Dart before 3.15 can end the whole process, on Linux and macOS, when an
  # isolate ends while it lists a folder (dart-lang/sdk#65361), and every test
  # file ends one. Such a run says nothing about the tests: once more, and
  # only then. What Dart says of such an end goes to the error output.
  for _ in 1 2; do
    # shellcheck disable=SC2086 # one argument per file, and none for no number
    if (cd "$1" && dart test --reporter=expanded $at_once $files) 2>&1 | tee "$log"; then return 0; fi
    grep -q 'dart::bin::Directory::List' "$log" || break
    echo "::warning title=$1::dart-lang/sdk#65361 ended the test process"
  done
  # The tests that failed and how, as a note on the run: anybody can read
  # that, the log only who is signed in.
  grep -A 8 '\[E\]' "$log" | tr -d '\r' | cut -c1-240 | head -n 60 |
    awk -v t="$1" 'BEGIN { printf "::error title=%s::", t } { gsub(/%/, "%25"); printf "%s%%0A", $0 } END { print "" }' || true
  return 1
}

if [ ! -s "$list" ]; then
  echo "::error::no test file for shard $DARAVEL_CI_SHARD of $DARAVEL_CI_SHARDS"
  exit 1
fi
red=""
for package in $(cut -f1 "$list" | uniq); do
  if ! run_package "$package"; then red="$red $package"; fi
done
if [ -n "$red" ]; then
  echo "::error::failed:$red"
  exit 1
fi
