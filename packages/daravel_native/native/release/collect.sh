#!/usr/bin/env bash
# collect.sh <directory of the built files> <directory of the release>:
# takes into the release the library of every target that was loaded from
# Dart, with SHA256SUMS and the notices of what is linked into it, and says
# what became of each target (also to $GITHUB_STEP_SUMMARY). Fails when a
# target of the release is missing, was not loaded, or is another file than
# the one that was loaded.
set -euo pipefail
from=${1:?usage: collect.sh <built files> <release>}
to=${2:?usage: collect.sh <built files> <release>}
package=$(cd "$(dirname "$0")/../.." && pwd)
mkdir -p "$to"
[ -z "$(ls -A "$to")" ] || { echo "collect.sh: $to is not empty" >&2; exit 1; }

# As CorePins.targets (lib/src/hook/core_release.dart).
release='linux-x64 linux-arm64 macos-arm64 macos-x64'
bad=0
table=$'| Target | In the release | SHA-256 |\n|---|---|---|\n'
for target in $release; do
  case $target in macos-*) name=libdaravel_native-$target.dylib ;; *) name=libdaravel_native-$target.so ;; esac
  if [ ! -s "$from/$name" ]; then
    state='**NO: not built**' sum=
  else
    sum=$(sha256sum "$from/$name" | cut -d' ' -f1)
    if [ ! -s "$from/$name.loaded" ]; then
      state='**NO: not loaded from Dart**'
    elif [ "$(cat "$from/$name.loaded")" != "$sum" ]; then
      state='**NO: another file than the one that was loaded**'
    else
      state='yes: loaded from Dart, served a request'
      cp "$from/$name" "$to/"
    fi
  fi
  [[ $state == yes* ]] || { bad=1; echo "::error title=$target::$target: $state"; }
  table+="| $target | $state | ${sum:+\`$sum\`} |"$'\n'
done
for target in linux-x64-musl linux-arm64-musl; do
  state='no: **not loaded**, there is no Dart SDK for musl'
  [ -s "$from/libdaravel_native-$target.so" ] || state+='; **not built** either'
  table+="| $target | $state | |"$'\n'
done
state='no: **not for release**, the idle helper on Windows is a stand-in that wakes every millisecond'
[ -s "$from/daravel_native-windows-x64.dll.loaded" ] || state+='; **not built or not loaded** in this run'
table+="| windows-x64 | $state | |"$'\n'

printf '%s' "$table" | tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
[ "$bad" = 0 ] || exit 1
cp "$package/THIRD_PARTY_NOTICES.md" "$to/"
(cd "$to" && sha256sum -- * > SHA256SUMS && cat SHA256SUMS)
