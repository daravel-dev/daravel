#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")"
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
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
cp -- "${2:-SqlQueue.tla}" "$work/SqlQueue.tla"
cp -- "${1:-Control}.cfg" "$work/Check.cfg"
cd -- "$work"
# The Java that comes with an IDE of JetBrains (25.0.4) loses some of what it
# writes to two files at once, unless told so; to others that says nothing. TLC
# ended with "Division by zero" then.
timeout 175s java -Djbr.java.io.use.nio=false \
  -XX:+UseParallelGC -Xmx4g -cp "$jar" tlc2.TLC \
  -workers "${TLC_WORKERS:-4}" -seed 21 -fp "${TLC_FP:-27}" -lncheck final -config Check.cfg SqlQueue.tla
