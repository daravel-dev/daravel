#!/usr/bin/env bash
# load.sh <target> <directory>: bundles the library of <target> from
# <directory> with tool/core_smoke.dart, as `dart build cli` bundles it with
# an application, and serves one HTTP request with it on this machine. On
# success it writes <directory>/<file>.loaded with the SHA-256 of what it
# loaded; collect.sh releases no file without that.
#
# It writes the path into the pubspec.yaml of the workspace while it runs
# (`dart` reads user defines nowhere else), so not in a checkout somebody
# is working in at that moment.
set -euo pipefail
target=${1:?usage: load.sh <target> <directory>}
dir=$(cd "${2:?usage: load.sh <target> <directory>}" && pwd)
package=$(cd "$(dirname "$0")/../.." && pwd)
root=$(cd "$package/../.." && pwd)

case $target in
  *-musl)
    # Not hidden behind a green job: nobody has loaded this library from Dart.
    message="$target is NOT LOADED: there is no Dart SDK for musl, so no Dart program on Alpine can load it. It was built and its links were checked, nothing more, and it is not released."
    echo "::error title=$target not loaded::$message"
    exit 1 ;;
  windows-*) name=daravel_native-$target.dll ;;
  macos-*) name=libdaravel_native-$target.dylib ;;
  *) name=libdaravel_native-$target.so ;;
esac
[ -s "$dir/$name" ] || { echo "::error::$target: no file $name to load"; exit 1; }

sum() { if command -v sha256sum > /dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | cut -d' ' -f1; }

pubspec=$root/pubspec.yaml
! grep -q '^hooks:' "$pubspec" || { echo "load.sh: $pubspec has a hooks: section already" >&2; exit 1; }
work=$(mktemp -d)
cp "$pubspec" "$work/pubspec.yaml"
trap 'cp "$work/pubspec.yaml" "$pubspec"; rm -rf "$work"' EXIT
# Git Bash's /d/a/... is no path for Dart.
file=$dir/$name
! command -v cygpath > /dev/null || file=$(cygpath -m "$file")
printf '\nhooks:\n  user_defines:\n    daravel_native:\n      core_lib: "%s"\n' "$file" >> "$pubspec"

(cd "$package" && dart build cli -t tool/core_smoke.dart -o "$work/build")
app=$work/build/bundle/bin/core_smoke
[ -x "$app" ] || app+=.exe
"$app"

case $target in
  linux-*)
    # shellcheck disable=SC2206 # words are meant to split
    run=(docker run --rm ${DOCKER_ARGS:-} --network none)
    # The oldest system it is for: the same bundle where glibc is 2.28.
    base=$(sed -n "s/^base_${target#linux-}=//p" "$package/native/release/build.sh")
    # On arm64 a program of Dart itself asks for glibc 2.34; check.sh has seen
    # that the library does not.
    [ "$target" != linux-arm64 ] ||
      base=quay.io/pypa/manylinux_2_34_aarch64@sha256:9499a83a7cf5aadb19f1cc97e3c91a26fc9e0dbf364601dd73a35c0fe140887e
    "${run[@]}" -v "$work/build/bundle:/app:ro" "$base" \
      sh -ec 'ldd --version | head -n 1; /app/bin/core_smoke'
    # The smallest: nothing but the /runtime of Dart's image (dart:3.14.2, for
    # both architectures), which that image offers for a `FROM scratch`.
    dart=dart@sha256:5785392039a40391f13e9c437676e9801b2457e9345d62d262e00b4ac6c4b591
    image=$(docker build -q -f - "$work/build/bundle" << END
FROM $dart AS dart
FROM scratch
COPY --from=dart /runtime/ /
COPY . /app/
END
)
    echo "FROM scratch, with Dart's /runtime:"
    "${run[@]}" "$image" /app/bin/core_smoke
    docker rmi "$image" > /dev/null ;;
esac
sum "$dir/$name" > "$dir/$name.loaded"
echo "$target: loaded $(cat "$dir/$name.loaded")"
