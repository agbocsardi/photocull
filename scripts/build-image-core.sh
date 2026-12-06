#!/usr/bin/env bash
# Build image-core's Rust staticlib where Package.swift looks for it:
# .build/image-core/lib/libphotocull_image.a (docs/IMAGE-PIPELINE.md §4).
# The path is fixed and relative to the package root, so the Mac app, the
# Linux server and the Docker build all resolve the same -L.
#
# A no-op when nothing changed: cargo decides, and the library is only
# republished when its bytes differ, so SwiftPM does not relink needlessly.
#
# Usage: scripts/build-image-core.sh
# Environment:
#   UNIVERSAL=1  macOS only: build arm64 + x86_64 and lipo them into one .a
#                (required for `swift build --arch arm64 --arch x86_64`).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MANIFEST="$ROOT/image-core/Cargo.toml"
OUT_DIR="$ROOT/.build/image-core/lib"
OUT="$OUT_DIR/libphotocull_image.a"
mkdir -p "$OUT_DIR"

die() { echo "build-image-core: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "$1 is required to build image-core: $2"; }

need cargo 'install Rust with rustup (https://rustup.rs)'
need cmake 'install cmake (Homebrew: brew install cmake, Debian/Ubuntu: apt-get install cmake)'
# libjpeg-turbo writes its x86_64 SIMD assembly with nasm; arm64 needs none.
if [[ $(uname -m) == x86_64 || ${UNIVERSAL:-0} == 1 ]]; then
  need nasm 'install nasm (Homebrew: brew install nasm, Debian/Ubuntu: apt-get install nasm)'
fi

# The package's platform is macOS 14, so the library must not demand more.
if [[ $(uname -s) == Darwin ]]; then
  export MACOSX_DEPLOYMENT_TARGET=14.0
fi

# Keep cargo's artifacts inside the git-ignored .build/ and incremental.
export CARGO_TARGET_DIR="$ROOT/.build/image-core/target"

# Replace the published library only when its bytes changed: an unconditional
# copy would change the mtime and make every later `swift build` relink.
publish() {
  local src=$1 dest=$2 stage
  [[ -f "$src" ]] || die "cargo produced no $src"
  if [[ -f "$dest" ]] && cmp -s "$src" "$dest"; then return 0; fi
  mkdir -p "$(dirname "$dest")"
  stage=$(mktemp "$dest.XXXXXXXX")
  cp "$src" "$stage"
  chmod 0644 "$stage"
  mv -f "$stage" "$dest"
}

build() { # [target triple]
  local args=(build --release --locked --quiet --manifest-path "$MANIFEST")
  if [[ -n ${1:-} ]]; then args+=(--target "$1"); fi
  echo "==> cargo ${args[*]}"
  cargo "${args[@]}"
}

if [[ ${UNIVERSAL:-0} == 1 ]]; then
  [[ $(uname -s) == Darwin ]] || die 'UNIVERSAL=1 builds a macOS universal library'
  need lipo 'install the Xcode command line tools (xcode-select --install)'
  need rustup 'install Rust with rustup (https://rustup.rs)'
  for triple in aarch64-apple-darwin x86_64-apple-darwin; do
    if ! rustup target list --installed | grep -qx "$triple"; then
      echo "==> rustup target add $triple"
      rustup target add "$triple"
    fi
    build "$triple"
  done
  stage=$(mktemp "$OUT_DIR/.universal-XXXXXXXX")
  lipo -create \
    "$CARGO_TARGET_DIR/aarch64-apple-darwin/release/libphotocull_image.a" \
    "$CARGO_TARGET_DIR/x86_64-apple-darwin/release/libphotocull_image.a" \
    -output "$stage"
  publish "$stage" "$OUT"
  rm -f "$stage"
else
  build
  publish "$CARGO_TARGET_DIR/release/libphotocull_image.a" "$OUT"
fi

echo "==> image-core: $OUT"
