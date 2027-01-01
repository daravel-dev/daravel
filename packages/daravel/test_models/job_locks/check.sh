#!/usr/bin/env bash
# check.sh: runs TLC on every configuration (README.md names them).
# check.sh UniqueOne [Single]: on one, or on one property of it alone, for a
# shortest trace. Gives back TLC's exit code: 0, 12 for a broken invariant, 13
# for a broken temporal property.
#
# TLC is tla2tools.jar: the path in TLA2TOOLS or TLA2TOOLS_JAR, or release
# v1.7.4, loaded once into the user's cache. Its checksum must be a known one.
set -euo pipefail
cd -- "$(dirname -- "$0")"
if (($# == 0)); then
  for cfg in *.cfg; do
    echo "=== ${cfg%.cfg}"
    bash check.sh "${cfg%.cfg}"
  done
  exit
fi
jar=${TLA2TOOLS:-${TLA2TOOLS_JAR:-${XDG_CACHE_HOME:-$HOME/.cache}/daravel/tla2tools-v1.7.4.jar}}
if [[ ! -f $jar && -z ${TLA2TOOLS:-}${TLA2TOOLS_JAR:-} ]]; then
  mkdir -p -- "$(dirname "$jar")"
  curl -fsSL -o "$jar.$$" https://github.com/tlaplus/tlaplus/releases/download/v1.7.4/tla2tools.jar
  mv -- "$jar.$$" "$jar"
fi
case $(sha256sum < "$jar" | cut -d' ' -f1) in
  936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88|\
b6cd3c359d6b9f5ee8af6699fb8e0e87606cbbff644954fbe79fd8f4b68da6f7) ;;
  *) echo "Unknown tla2tools.jar" >&2; exit 2 ;;
esac
[[ -f $1.cfg ]] || { echo "Unknown configuration $1" >&2; exit 2; }
# UniqueOne and UniqueTwo are of Unique.tla, the others of Overlap.tla.
case $1 in Unique*) module=Unique ;; *) module=Overlap ;; esac
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
# mutants.sh gives a changed module.
cp -- "${MODULE:-$module.tla}" "$work/$module.tla"
cp -- "$1.cfg" "$work/Check.cfg"
workers=${TLC_WORKERS:-2}
if [[ -n ${2:-} ]]; then
  definition=$(grep -E "^$2 ==" "$module.tla") ||
    { echo "Unknown property $2" >&2; exit 2; }
  sed -i -E '/^(INVARIANT|PROPERT)/d' "$work/Check.cfg"
  if [[ $definition =~ (~\>|\[\]\[) ]]; then
    echo "PROPERTY $2" >> "$work/Check.cfg"
  else
    echo "INVARIANT $2" >> "$work/Check.cfg"
  fi
  workers=1 # A trace is a shortest one then.
fi
cd -- "$work"
# The Java that comes with an IDE of JetBrains (25.0.4) loses some of what it
# writes to two files at once, unless told so; to others that says nothing. TLC
# ended with "Division by zero" then.
timeout "${TLC_TIMEOUT:-175s}" java -Djbr.java.io.use.nio=false \
  -Djava.io.tmpdir=. \
  -XX:+UseParallelGC -Xmx"${TLC_HEAP:-1g}" -cp "$jar" tlc2.TLC \
  -workers "$workers" -seed 21 -fp "${TLC_FP:-27}" -lncheck final \
  -config Check.cfg "$module.tla"
