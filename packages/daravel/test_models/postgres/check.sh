#!/usr/bin/env bash
# check.sh: runs TLC on every configuration (README.md names them).
# check.sh Recovery [Once]: on one, or on one property of it alone, for a
# shortest trace. Gives back TLC's exit code: 0, 12 for a broken invariant, 13
# for a broken temporal property.
#
# TLC is tla2tools.jar: the path in TLA2TOOLS, or release v1.7.4, loaded once
# into the user's cache. Its checksum must be one of those below. (v1.8.0 is
# a pre-release whose file is replaced by every build, so it is not loaded.)
set -euo pipefail
cd -- "$(dirname -- "$0")"
version=v1.7.4
known='936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88 v1.7.4
b6cd3c359d6b9f5ee8af6699fb8e0e87606cbbff644954fbe79fd8f4b68da6f7 v1.8.0, build of 2026-12-16'

if (($# == 0)); then
  for cfg in *.cfg; do
    # Needs a recorded run: test/database/postgres_traces_test.dart.
    [[ $cfg = *Trace.cfg ]] && continue
    echo "=== ${cfg%.cfg}"
    "./$(basename -- "$0")" "${cfg%.cfg}"
  done
  exit
fi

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
name=$1
property=${2:-}
module=$name
[[ -f $name.cfg ]] || { echo "Unknown configuration $name" >&2; exit 2; }
cp -- "$name.cfg" "$work/One.cfg"
# mutants.sh gives a changed module.
cp -- "${MODULE:-$module.tla}" "$work/$module.tla"
if [[ -n $property ]]; then
  definition=$(grep -E "^$property ==" "$module.tla") ||
    { echo "Unknown property $property of $module" >&2; exit 2; }
  sed -i -E '/^(INVARIANT|PROPERTY)/d' "$work/One.cfg"
  if [[ $definition =~ (\<\>|~\>|\[\]\[) ]]; then
    echo "PROPERTY $property" >> "$work/One.cfg"
  else
    echo "INVARIANT $property" >> "$work/One.cfg"
  fi
fi
cd -- "$work"
# One worker, when somebody asks for one property: a trace is a shortest one.
workers=${TLC_WORKERS:-2}
[[ -n $property || -n ${MODULE:-} ]] && workers=1
# The Java that comes with an IDE of JetBrains (25.0.4) loses some of what it
# writes to two files at once, unless told so; to others that says nothing. TLC
# ended with "Division by zero" then.
timeout -k 3s "${TLC_TIMEOUT:-300s}" java -Djbr.java.io.use.nio=false \
  -Djava.io.tmpdir="$work" \
  -XX:+UseSerialGC -Xmx"${TLC_HEAP:-2g}" -cp "$jar" tlc2.TLC \
  -workers "$workers" -fp "${TLC_FP:-27}" -lncheck final \
  -metadir "$work/states" -config One.cfg "$module.tla"
