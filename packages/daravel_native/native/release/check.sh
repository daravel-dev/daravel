#!/usr/bin/env bash
# check.sh <target> <directory>: what the library of <target> needs from the
# system it is loaded on, without loading it. Prints it, and fails when that
# is more than it may be.
set -euo pipefail
target=$1
fail() { echo "check.sh: $target: $*" >&2; exit 1; }
case $target in
  linux-*) file=$2/libdaravel_native-$target.so ;;
  macos-*) file=$2/libdaravel_native-$target.dylib ;;
  windows-*) file=$2/daravel_native-$target.dll ;;
  *) fail "no such target" ;;
esac
[ -s "$file" ] || fail "no file $file"

# allowed <regular expression> <names...>: nothing else is linked to.
allowed() {
  local only=$1 name; shift
  for name in "$@"; do
    [[ $name =~ ^($only)$ ]] || fail "needs $name"
  done
}

case $target in
  linux-*)
    dynamic=$(readelf -d "$file")
    needed=$(sed -n 's/.*(NEEDED).*\[\(.*\)\]$/\1/p' <<< "$dynamic")
    machine=$(readelf -h "$file" | sed -n 's/^ *Machine: *//p')
    case $target in
      *x64*) [[ $machine == *X86-64* ]] || fail "is for $machine" ;;
      *arm64*) [[ $machine == AArch64 ]] || fail "is for $machine" ;;
    esac
    # In the versions it needs of other libraries (`readelf -V`).
    versions=$(readelf -V "$file")
    glibc=$({ grep -o 'GLIBC_[0-9.]*' || true; } <<< "$versions" | sort -Vu | tail -n 1)
    # shellcheck disable=SC2086 # one name a word
    case $target in
      *-musl)
        [ -z "$glibc" ] || fail "asks for $glibc"
        allowed 'libc\.musl-(x86_64|aarch64)\.so\.1' $needed ;;
      *)
        [ "$(printf '%s\n' "$glibc" GLIBC_2.28 | sort -V | tail -n 1)" = GLIBC_2.28 ] ||
          fail "asks for $glibc, newer than 2.28"
        [ -n "$glibc" ] || fail "names no version of glibc"
        # On glibc 2.28 libdl and libpthread are files of their own; all of
        # these are in the /runtime of Dart's image.
        allowed 'lib(c|m)\.so\.6|lib(dl|pthread)\.so\.[02]|librt\.so\.1|ld-linux.*' $needed ;;
    esac
    # shellcheck disable=SC2086 # one line
    echo "$target: needs" $needed "${glibc:+(up to $glibc)}" ;;
  macos-*)
    archs=$(lipo -archs "$file")
    case $target in
      *arm64) [ "$archs" = arm64 ] || fail "is for $archs" ;;
      *x64) [ "$archs" = x86_64 ] || fail "is for $archs" ;;
    esac
    # In a variable first: a failure inside the arguments of `allowed`
    # would pass for a library that needs nothing.
    listed=$(otool -L "$file")
    # The first two lines name the file and the library itself.
    needed=$(tail -n +3 <<< "$listed" | awk '{print $1}')
    [ -n "$needed" ] || fail "otool names no library"
    # shellcheck disable=SC2086 # one name a word
    allowed '/usr/lib/.*|/System/Library/.*' $needed
    echo "$listed"
    otool -l "$file" | grep -A 4 -E 'LC_BUILD_VERSION|LC_VERSION_MIN' ;;
  windows-*)
    # Nothing on the runner lists what a DLL needs without a search for
    # Visual Studio's tools; the load is the check.
    echo "$target: what it links to is not checked" ;;
esac
wc -c "$file"
