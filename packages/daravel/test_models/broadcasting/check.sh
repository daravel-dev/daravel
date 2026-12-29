#!/usr/bin/env bash
# check.sh [check]: runs TLC on one configuration (README.md names them), or
# on all of them, and gives back its exit code: 0, 12 for a broken invariant,
# 13 for a broken temporal property.
#
# TLC is tla2tools.jar: the path in TLA2TOOLS, or release v1.7.4, loaded once
# into the user's cache. Its checksum must be one of those below. (v1.8.0 is
# a pre-release whose file is replaced by every build, so it is not loaded.)
set -euo pipefail
cd -- "$(dirname -- "$0")"
version=v1.7.4
known='936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88 v1.7.4
b6cd3c359d6b9f5ee8af6699fb8e0e87606cbbff644954fbe79fd8f4b68da6f7 v1.8.0, build of 2026-12-16'
all='Presence Relay Listing ListingCluster SQL SQLFound Redis RedisFound Cluster ClusterFound'
all+=' Rounds Mends Scripts Losses LossMends'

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

module_of() {
  case $1 in
    SQL* | Redis* | Cluster*) echo Lease ;;
    Listing*) echo Listing ;;
    Rounds | *Mends | Scripts | Losses) echo Reconcile ;;
    *) echo "$1" ;;
  esac
}

# run <configuration> <configuration file> <module file> [workers]
run() {
  local name=$1 cfg=$2 source=$3 workers=${4:-${TLC_WORKERS:-4}} module
  module=$(module_of "$name")
  mkdir -p -- "$work/$name"
  # There: newer versions write a specification of the trace beside it.
  cp -- "$source" "$work/$name/$module.tla"
  cp -- "$cfg" "$work/$name/run.cfg"
  (
    cd -- "$work/$name"
    # The Java that comes with an IDE of JetBrains (25.0.4) loses some of what it
    # writes to two files at once, unless told so; to others that says nothing. TLC
    # ended with "Division by zero" then.
    timeout -k 3s "${TLC_TIMEOUT:-465s}" java -Djbr.java.io.use.nio=false \
      -Djava.io.tmpdir="$work/$name" \
      -XX:+UseSerialGC -Xmx"${TLC_HEAP:-2g}" -cp "$jar" tlc2.TLC \
      -workers "$workers" -fp "${TLC_FP:-27}" -lncheck final -metadir "$work/$name/states" \
      -config run.cfg "$module.tla"
  )
}

case ${1:-all} in
  all)
    # Beside each other, one worker each.
    for name in $all; do
      while (( $(jobs -rp | wc -l) >= ${TLC_WORKERS:-4} )); do wait -n || true; done
      { rc=0; run "$name" "$name.cfg" "$(module_of "$name").tla" 1 \
          > "$work/$name.log" 2>&1 || rc=$?; echo "$rc" > "$work/$name.rc"; } &
    done
    wait
    worst=0
    for name in $all; do
      rc=$(< "$work/$name.rc")
      if [[ $rc = 0 ]]; then
        echo "$name: holds. $(grep 'distinct states found' "$work/$name.log" | tail -1)"
      else
        cat "$work/$name.log" >&2
        echo "$name: exit $rc" >&2
        worst=$rc
      fi
    done
    exit "$worst"
    ;;
  mutant)
    # mutant <configuration> <the changed module>: see mutants.sh.
    run "$2" "$2.cfg" "$3" 1
    ;;
  *.*)
    # <configuration>.<property>: one property alone, with one worker, so that
    # the trace is a shortest one.
    name=${1%%.*} property=${1#*.} kind=INVARIANT
    [[ -f $name.cfg ]] && grep -Eq "^$property ==" "$(module_of "$name").tla" ||
      { echo "Unknown check $1" >&2; exit 2; }
    [[ $name = *Found || $name = *Mends ]] && kind=PROPERTY
    sed '/^\(INVARIANT\|PROPERTY\)/d' "$name.cfg" > "$work/one.cfg"
    echo "$kind $property" >> "$work/one.cfg"
    run "$name" "$work/one.cfg" "$(module_of "$name").tla" 1
    ;;
  *)
    [[ -f $1.cfg ]] || { echo "Unknown check $1" >&2; exit 2; }
    run "$1" "$1.cfg" "$(module_of "$1").tla"
    ;;
esac
