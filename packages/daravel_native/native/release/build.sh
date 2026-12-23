#!/usr/bin/env bash
# build.sh <target> <directory>: the release library of one target, as
# <directory>/<file name of the release>, and the checks of what it links to
# (check.sh). .github/workflows/native-core.yml runs it, and so can anybody
# with Docker, for Linux on a machine of the same architecture; the sums of
# two builds can then be compared.
#
# Targets: linux-x64 linux-arm64 linux-x64-musl linux-arm64-musl
#          macos-arm64 macos-x64 windows-x64
#
# DOCKER_ARGS: more arguments for `docker run` (limits, a name).
set -euo pipefail
target=${1:?usage: build.sh <target> <directory>}
mkdir -p "${2:?usage: build.sh <target> <directory>}"
out=$(cd "$2" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
native=$(dirname "$here")

# Images by digest. rust:1.99.1-slim-bookworm and rust:1.99.1-alpine3.23 hold
# the compiler of rust-toolchain.toml and exist for both architectures; the
# base with glibc 2.28 (AlmaLinux 8 with a current GCC) is one per
# architecture.
rust_gnu=rust@sha256:f2c004e3d2d8b547e8cf7ffbc29205385f4e71d23e53e4e383065db5e9f822cd
rust_musl=rust@sha256:51e1b72c7f236093c084f6e3051239f033fba9e4c0c1430cc2ed479d0a3bd14c
# shellcheck disable=SC2034 # read by its name
base_x64=quay.io/pypa/manylinux_2_28_x86_64@sha256:70ef1f19865cfe172f19bc340a8937d119f29a00822803ae3f1880a6e5ae4de7
# shellcheck disable=SC2034 # read by its name
base_arm64=quay.io/pypa/manylinux_2_28_aarch64@sha256:1f465d74b21124b939ef162897c89b92d97d287e3e82480618edd5a9ae5126a6

channel=$(sed -n 's/^channel = "\(.*\)"$/\1/p' "$native/rust-toolchain.toml")

# The compiler that runs is the pinned one, not another that a runner or an
# image happens to have.
# shellcheck disable=SC2016 # for the shell in the container
pinned='test "$(rustc --version | cut -d" " -f2)" = "$CHANNEL" || { echo "rustc is $(rustc --version), not $CHANNEL" >&2; exit 1; }'

# in_container <image> <RUSTFLAGS>: the crates are fetched first, by their
# hashes in Cargo.lock; the build itself, which runs the build scripts of
# others, has no network. The sources are read-only.
#
# libgcc, which unwinds a panic, goes into the library: an image made from
# Dart's own /runtime has no libgcc_s.so.1, and neither has a plain Alpine.
# Rust asks the linker for `gcc_s` whatever -static-libgcc says, so it finds a
# libgcc_s.so here that names the static parts instead.
in_container() {
  local work
  work=$(mktemp -d)
  # shellcheck disable=SC2064 # the directory of now
  trap "rm -rf '$work'" EXIT
  mkdir "$work/cargo" "$work/target" "$work/libgcc"
  echo 'INPUT(-lgcc_eh -lgcc)' > "$work/libgcc/libgcc_s.so"
  # shellcheck disable=SC2206 # words are meant to split
  local run=(docker run --rm ${DOCKER_ARGS:-}
    --user "$(id -u):$(id -g)"
    -v "$native:/src:ro" -v "$work/cargo:/cargo" -v "$work/target:/target"
    -v "$work/libgcc:/libgcc:ro"
    -w /src -e HOME=/tmp -e CARGO_HOME=/cargo -e CARGO_TARGET_DIR=/target
    -e CHANNEL="$channel" -e RUSTFLAGS="$2 -Lnative=/libgcc -Clink-arg=-static-libgcc")
  "${run[@]}" "$1" sh -ec "$pinned; cargo fetch --locked"
  "${run[@]}" --network none "$1" cargo build --release --locked --offline --lib
  cp "$work/target/release/libdaravel_native.so" "$out/libdaravel_native-$target.so"
}

# on_host <RUSTFLAGS> <built file> <file name>
on_host() {
  (
    cd "$native"
    export CHANNEL="$channel" RUSTFLAGS="$1"
    bash -ec "$pinned"
    cargo build --release --locked --lib
  )
  cp "${CARGO_TARGET_DIR:-$native/target}/release/$2" "$out/$3"
}

case $target in
  linux-x64 | linux-arm64)
    base=base_${target#linux-}
    # No context: nothing of this checkout goes into the image.
    docker build -q --build-arg "RUST=$rust_gnu" --build-arg "BASE=${!base}" \
      -t daravel-native-build - < "$here/linux-gnu.Dockerfile"
    in_container daravel-native-build "--remap-path-prefix=/cargo=cargo" ;;
  linux-x64-musl | linux-arm64-musl)
    # Rust links musl statically unless told not to, and then makes no
    # shared library at all.
    in_container "$rust_musl" "--remap-path-prefix=/cargo=cargo -Ctarget-feature=-crt-static" ;;
  macos-arm64 | macos-x64)
    # `dart build cli` writes another install name into the library, which
    # needs the room this flag leaves.
    on_host "-Clink-arg=-Wl,-headerpad_max_install_names" \
      libdaravel_native.dylib "libdaravel_native-$target.dylib" ;;
  windows-x64)
    # The C runtime inside, so that it needs no Visual C++ redistributable.
    on_host "-Ctarget-feature=+crt-static" \
      daravel_native.dll "daravel_native-$target.dll" ;;
  *)
    echo "build.sh: no target $target" >&2
    exit 64 ;;
esac
bash "$here/check.sh" "$target" "$out"
