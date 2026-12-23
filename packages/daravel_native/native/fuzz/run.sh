#!/bin/sh
# run.sh <seconds> [target...]: every parser under libFuzzer and
# AddressSanitizer, with debug assertions. What `cargo fuzz run` does, with
# the pinned stable compiler. Run it where nothing else is: it runs what the
# fuzzers made up.
# `seeds.py corpus` first gives it a start. `run.sh build` only builds.
set -eu
cd "$(dirname "$0")"
seconds=$1; shift
[ $# -gt 0 ] || set -- http json records session
host=$(rustc -vV | sed -n 's/^host: //p')
export RUSTC_BOOTSTRAP=1 RUSTFLAGS="--cfg fuzzing -Zsanitizer=address -Cpasses=sancov-module -Cllvm-args=-sanitizer-coverage-level=4 -Cllvm-args=-sanitizer-coverage-inline-8bit-counters -Cllvm-args=-sanitizer-coverage-pc-table -Cllvm-args=-sanitizer-coverage-trace-compares -Cdebug-assertions -Ccodegen-units=1"
cargo build --locked --release --target "$host" --bins
[ "$seconds" != build ] || exit 0
out=${CARGO_TARGET_DIR:-target}/$host/release
for t in "$@"; do
  mkdir -p "corpus/$t" artifacts
  "$out/$t" -max_total_time="$seconds" -max_len=8192 -print_final_stats=1 -artifact_prefix="artifacts/$t-" "corpus/$t"
done
