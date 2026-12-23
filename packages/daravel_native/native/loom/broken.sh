#!/bin/sh
# Puts a fault into the two threads of ffi.rs, one at a time, in a copy of the
# core. Loom has to find each, and nothing where the change is none
# (VERIFYING.md says why those are none).
#
#     broken.sh [how a name begins]
set -eu
cd "$(dirname "$0")/.."
only=${1:-}
to=$(mktemp -d)
trap 'rm -rf "$to"' EXIT
cp -r Cargo.toml Cargo.lock rust-toolchain.toml src loom "$to"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target}/loom-broken" RUSTFLAGS="--cfg loom"
# Built sixteen times: that takes longer than the scenes.
export CARGO_PROFILE_RELEASE_LTO=off CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16

# fault <found|none> <name> <substitutions in perl, each of which has to find
# its place>
fault() {
  case $2 in "$only"*) ;; *) return 0 ;; esac
  perl -0pe "$3" src/ffi.rs > "$to/src/ffi.rs"
  # One that does not build, or does not run, has found nothing.
  run=$(cd "$to" && cargo test --release --locked --lib --no-run 2>&1) || { echo "$run"; exit 1; }
  run=$(echo "$run" | sed -n 's/^ *Executable.*(\(.*\))$/\1/p')
  # Three switches for what has to be found nowhere, two for the others. A
  # process for each scene: some of what Loom finds ends all of it.
  switches=2
  [ "$1" = found ] || switches=3
  for scene in $("$run" idle --list | sed -n 's/: test$//p'); do
    LOOM_MAX_PREEMPTIONS=$switches timeout 100 "$run" --exact "$scene" --nocapture > "$to/log" 2>&1 && continue
    said=$(grep -A 1 -m 1 ' panicked at ' "$to/log" | sed -n '2{s/; threads.*//;p}')
    [ -n "$said" ] || { cat "$to/log"; exit 1; }
    echo "$2: found by ${scene##*::}: $said"
    [ "$1" = found ] || exit 1
    return 0
  done
  echo "$2: nothing found"
  [ "$1" = none ] || exit 1
}
or='or die "its place is gone\n"'

fault found no-notify "s/\Q            self.cv.notify_one();\E// $or"
fault found asleep-after-the-wait "s/\Q                    p.asleep = true;\E\n(.*?\n)/\$1                    p.asleep = true;\n/ $or"
fault found no-wake-for-a-shorter-deadline "s/\Qlet _ = self.waker.wake();\E// $or"
fault found polls-said-too-late "s/\Q                p.polls = Some(p.due);\E\n(.*?\n.*?\n)/\$1self.parked.lock().unwrap().polls = Some(due);\n/ $or"
fault found armed-after-the-lock "s/\Q        self.armed.store(true, Ordering::Release);\E\n(        if p.asleep .*?\n        }\n)/\$1drop(p);\nself.armed.store(true, Ordering::Release);\n/s $or"
fault found closed-not-looked-at-after-the-wait "s/(\Qp.polls = None;\E\n).*?(            let late)/\$1\$2/s $or"
fault found close-does-not-wait-for-a-post "s/\Q    while p.posts {\E\n.*?\n    }\n// $or"
fault found close-not-told-of-the-post "s/(\Qmem::take(&mut p.posts) && self.closed.load(Ordering::Acquire) {\E\n).*?\n/\$1/ $or"
fault found post-said-too-late "s/\Qp.posts = (ready\E(.*?);\n *p\.posts\n( *};\n)/(ready\$1\n\$2self.parked.lock().unwrap().posts = posts;\n/s $or"
fault found arm-not-taken "s/\Qself.armed.swap(false, Ordering::AcqRel)\E/self.armed.load(Ordering::Acquire)/ $or"
fault found no-arm-at-the-close "s/\Q    l.arm(Some(l.base));\E// $or"
fault found closed-after-the-arm "s/\Q    l.closed.store(true, Ordering::Release);\E\n(.*?\n)/\$1    l.closed.store(true, Ordering::Release);\n/ $or"
fault found link-kept-at-the-close "s/\Qlet l = unsafe { Arc::from_raw(l as *const Link) };\E/let l = std::mem::ManuallyDrop::new(unsafe { Arc::from_raw(l as *const Link) });/ $or"

fault none armed-relaxed "s/(armed\.\w+\([^)]*)Ordering::\w+/\$1Ordering::Relaxed/g $or"
fault none closed-relaxed "s/(closed\.\w+\([^)]*)Ordering::\w+/\$1Ordering::Relaxed/g $or"
fault none all-relaxed "s/((?:armed|closed)\.\w+\([^)]*)Ordering::\w+/\$1Ordering::Relaxed/g $or"
fault none swap-in-two "s/\Qself.armed.swap(false, Ordering::AcqRel)\E/self.armed.load(Ordering::Acquire) && { self.armed.store(false, Ordering::Release); true }/ $or"
# The same with room between the two for a whole turn of Dart.
fault none swap-in-two-locks "s/\Qp.polls = None;\E/p.polls = None;\nlet took = self.armed.load(Ordering::Acquire);\ndrop(p);\nlet mut p = self.parked.lock().unwrap();/ $or;
  s/\Qself.armed.swap(false, Ordering::AcqRel)\E/took && { self.armed.store(false, Ordering::Release); true }/ $or"
