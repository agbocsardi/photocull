#!/bin/bash
# Golden-hash check for the portable image core (docs/IMAGE-PIPELINE.md §5).
#
# Every output of probe/preview/render/render_rgba/crop_rect/cover_scale is hashed
# and compared with the committed image-core/golden.txt. A mismatch means the bytes
# changed on this host: either the core regressed, or a deliberate change needs a
# RENDER_VERSION bump and a regenerated image-core/golden.txt:
#
#   CARGO_TARGET_DIR=.build/image-core/target cargo run --release --locked \
#     --manifest-path image-core/Cargo.toml --example golden -- \
#     --write image-core/golden.txt
#
# Needs the Rust toolchain plus cmake (nasm on x86_64) to build libjpeg-turbo.
# The target directory is the one build-image-core.sh uses, so the library and the
# vendored libjpeg-turbo are already warm; cargo's lock serialises the two if they
# ever overlap.
set -euo pipefail

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd -P)
export CARGO_TARGET_DIR=${CARGO_TARGET_DIR:-$ROOT/.build/image-core/target}
# Same as build-image-core.sh: a different value in the shared target dir would
# rebuild libjpeg-turbo for this OS and the next library build would link it.
if [[ $(uname -s) == Darwin ]]; then export MACOSX_DEPLOYMENT_TARGET=14.0; fi

exec cargo run --quiet --release --locked --manifest-path "$ROOT/image-core/Cargo.toml" \
  --example golden -- --check "$ROOT/image-core/golden.txt"
