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
    needed=$(readelf -d "$file" | sed -n 's/.*(NEEDED).*\[\(.*\)\]$/\1/p')
    machine=$(readelf -h "$file" | sed -n 's/^ *Machine: *//p')
    case $target in
      *x64*) [[ $machine == *X86-64* ]] || fail "is for $machine" ;;
      *arm64*) [[ $machine == AArch64 ]] || fail "is for $machine" ;;
    esac
    glibc=$(readelf --dyn-syms -W "$file" | { grep -o 'GLIBC_[0-9.]*' || true; } | sort -Vu | tail -n 1)
    # shellcheck disable=SC2086 # one name a word
    case $target in
      *-musl)
        [ -z "$glibc" ] || fail "asks for $glibc"
        allowed 'libc\.musl-(x86_64|aarch64)\.so\.1|libgcc_s\.so\.1' $needed ;;
      *)
        [ "$(printf '%s\n' "$glibc" GLIBC_2.28 | sort -V | tail -n 1)" = GLIBC_2.28 ] ||
          fail "asks for $glibc, newer than 2.28"
        allowed 'lib(c|m|dl|pthread|rt)\.so\.6|lib(dl|pthread|rt)\.so\.[012]|libgcc_s\.so\.1|ld-linux.*' $needed ;;
    esac
    # shellcheck disable=SC2086 # one line
    echo "$target: needs" $needed "${glibc:+(up to $glibc)}" ;;
  macos-*)
    archs=$(lipo -archs "$file")
    case $target in
      *arm64) [ "$archs" = arm64 ] || fail "is for $archs" ;;
      *x64) [ "$archs" = x86_64 ] || fail "is for $archs" ;;
    esac
    # The first two lines name the file and the library itself.
    # shellcheck disable=SC2046
    allowed '/usr/lib/.*|/System/Library/.*' $(otool -L "$file" | tail -n +3 | awk '{print $1}')
    otool -L "$file"
    otool -l "$file" | grep -A 4 -E 'LC_BUILD_VERSION|LC_VERSION_MIN' ;;
  windows-*)
    # Nothing on the runner lists what a DLL needs without a search for
    # Visual Studio's tools; the load is the check.
    echo "$target: what it links to is not checked" ;;
esac
wc -c "$file"
