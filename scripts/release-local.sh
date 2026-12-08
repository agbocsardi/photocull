#!/usr/bin/env bash
# Build a release DMG locally, the same way .github/workflows/release.yml does:
# universal image-core, PhotoCullTests, universal DMG stamped with VERSION.
#
#   scripts/release-local.sh 0.2.1            # dist/PhotoCull-0.2.1.dmg
#   PUBLISH=1 scripts/release-local.sh 0.2.1  # also tag v0.2.1, push it and
#                                             # publish the DMG with gh
#
# With PUBLISH=1 the pushed tag also starts the GitHub workflow; it builds its
# own DMG and fails at `gh release create` because the release already exists.
# Nothing is mounted or installed.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VERSION="${1:?usage: $0 <version, e.g. 0.2.1>}"
VERSION="${VERSION#v}"
TAG="v$VERSION"
DMG="$ROOT/dist/PhotoCull-$VERSION.dmg"
cd "$ROOT"

if [ "${PUBLISH:-0}" = 1 ]; then
  [ -z "$(git status --porcelain)" ] || { echo "working tree is dirty; commit first" >&2; exit 1; }
  ! git rev-parse -q --verify "refs/tags/$TAG" >/dev/null || { echo "$TAG already exists" >&2; exit 1; }
fi

UNIVERSAL=1 scripts/build-image-core.sh
swift run PhotoCullTests
UNIVERSAL=1 VERSION="$VERSION" BUILD_NUMBER="$(git rev-list --count HEAD)" scripts/build-dmg.sh
mv dist/PhotoCull.dmg "$DMG"
echo "==> $DMG"

if [ "${PUBLISH:-0}" = 1 ]; then
  git tag -a "$TAG" -m "PhotoCull $TAG"
  git push origin "$TAG"
  gh release create "$TAG" "$DMG" --title "PhotoCull $TAG" --generate-notes
fi
