#!/usr/bin/env bash
# check.sh [check [configuration]]: runs TLC on one configuration (README.md
# names them) or on one property with the constants of a configuration, and
# gives back its exit code: 0, 12 for a broken invariant, 13 for a broken
# temporal property.
#
# TLC is tla2tools.jar: the path in TLA2TOOLS, or release v1.7.4, loaded once
# into the user's cache. Its checksum must be one of those below. (v1.8.0 is
# a pre-release whose file is replaced by every build, so it is not loaded.)
set -euo pipefail
cd -- "$(dirname -- "$0")"
version=v1.7.4
known='936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88 v1.7.4
b6cd3c359d6b9f5ee8af6699fb8e0e87606cbbff644954fbe79fd8f4b68da6f7 v1.8.0, build of 2026-12-16'

jar=${TLA2TOOLS:-${XDG_CACHE_HOME:-$HOME/.cache}/daravel/tla2tools-$version.jar}
if [[ ! -f $jar ]]; then
  if [[ -n ${TLA2TOOLS:-} ]]; then
    echo "TLA2TOOLS: no file $jar" >&2
    exit 2
  fi
  mkdir -p -- "$(dirname -- "$jar")"
  part=$(mktemp "$jar.XXXXXXXX")
  curl -fsSL -o "$part" \
    "https://github.com/tlaplus/tlaplus/releases/download/$version/tla2tools.jar" ||
    { rm -f -- "$part"; exit 2; }
  mv -- "$part" "$jar"
fi
if ! grep -q "^$(sha256sum < "$jar" | cut -d' ' -f1) " <<< "$known"; then
  printf '%s is none of these tla2tools.jar:\n%s\n' "$jar" "$known" >&2
  exit 2
fi

work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
workers=${TLC_WORKERS:-4}
module=$PWD/Queue.tla
case ${1:-Control} in
  mutant)
    module=${2:?the changed Queue.tla}
    cfg=$PWD/${3:-Control}.cfg
    ;;
  *)
    cfg=$PWD/${1:-Control}.cfg
    if [[ ! -f $cfg ]]; then
      # The name of one property: alone, with one worker, so that the trace is
      # a shortest one.
      grep -Eq "^$1 ==" Queue.tla || { echo "Unknown check $1" >&2; exit 2; }
      workers=1
      cfg=$work/One.cfg
      sed '/^INVARIANT/,$d' "${2:-Control}.cfg" > "$cfg"
      echo "INVARIANT Shape Guarded $1" >> "$cfg"
    fi
    ;;
esac
# There: newer versions write a specification of the trace beside the module.
cp -- "$module" "$work/Queue.tla"
cd -- "$work"
# The Java that comes with an IDE of JetBrains (25.0.4) loses some of what it
# writes to two files at once, unless told so; to others that says nothing. TLC
# ended with "Division by zero" then.
timeout -k 3s "${TLC_TIMEOUT:-465s}" java -Djbr.java.io.use.nio=false \
  -Djava.io.tmpdir="$work" \
  -XX:+UseParallelGC -Xmx"${TLC_HEAP:-6g}" -cp "$jar" tlc2.TLC \
  -workers "$workers" -fp "${TLC_FP:-27}" -lncheck final \
  -metadir "$work/states" -config "$cfg" Queue.tla
