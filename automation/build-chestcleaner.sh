#!/usr/bin/env bash
# Build the pinned Awepeeps ChestCleaner fork from source and verify its
# artifact hash against the manifest. Requires git and Docker: the build runs in a
# digest-pinned JDK 25 Maven image, so no local Java toolchain is needed.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
src_env="${CHESTCLEANER_SOURCE_ENV:-$ROOT/config/sources/chestcleaner.env}"
die() { echo "build-chestcleaner: $*" >&2; exit 2; }
[[ -f "$src_env" && ! -L "$src_env" ]] || die "missing $src_env; copy config/sources/chestcleaner.env.example and fill it in"
# shellcheck source=/dev/null
source "$src_env"
: "${CHESTCLEANER_SOURCE_REPOSITORY:?set CHESTCLEANER_SOURCE_REPOSITORY in $src_env}"
: "${CHESTCLEANER_SOURCE_COMMIT:?set CHESTCLEANER_SOURCE_COMMIT in $src_env}"
: "${CHESTCLEANER_VERSION:?set CHESTCLEANER_VERSION in $src_env}"
# Plugin source lives in the independent maintained repository.
[[ "$CHESTCLEANER_SOURCE_REPOSITORY" == "https://github.com/awepeeps/chestcleaner.git" ]] || die 'CHESTCLEANER_SOURCE_REPOSITORY must be the chestcleaner repository'
[[ "$CHESTCLEANER_SOURCE_COMMIT" =~ ^[0-9a-f]{40}$ ]] || die 'CHESTCLEANER_SOURCE_COMMIT must be a full 40-character commit'
[[ "$CHESTCLEANER_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+-awepeeps\.[0-9]+$ ]] || die 'CHESTCLEANER_VERSION must look like x.y.z-awepeeps.n'

manifest="${PLUGIN_MANIFEST:-$ROOT/plugins/plugins.list}"
[[ -f "$manifest" ]] || die "manifest not found: $manifest"

BUILD_DIR="$(mktemp -d "${TMPDIR:-/tmp}/awepeeps-chestcleaner-build.XXXXXX")"
trap 'rm -rf -- "$BUILD_DIR"' EXIT
git clone --quiet --no-checkout "$CHESTCLEANER_SOURCE_REPOSITORY" "$BUILD_DIR/source"
git -C "$BUILD_DIR/source" checkout --quiet --detach "$CHESTCLEANER_SOURCE_COMMIT"
[[ "$(git -C "$BUILD_DIR/source" rev-parse HEAD)" == "$CHESTCLEANER_SOURCE_COMMIT" ]] || die 'checked-out commit does not match the pin'

# Pinned by digest so a moving tag cannot silently change the artifact.
MAVEN_IMAGE="maven:3.9.16-eclipse-temurin-25@sha256:93b8a14ea2f412782e4e842651273b4d903e35cc496284f178fbbe2d67d00976"
docker run --rm --platform linux/amd64 \
  --user "$(id -u):$(id -g)" \
  --env MAVEN_CONFIG=/tmp/maven \
  --env MAVEN_OPTS=-Duser.home=/tmp \
  --env CHESTCLEANER_VERSION="$CHESTCLEANER_VERSION" \
  --volume "$BUILD_DIR/source:/source:ro" \
  --volume "$BUILD_DIR:/build" \
  "$MAVEN_IMAGE" \
  sh -ec '
    build_dir="$(mktemp -d /tmp/chestcleaner-build.XXXXXX)"
    cp -R /source/. "$build_dir/"
    find "$build_dir" -type d -exec chmod 0755 {} +
    find "$build_dir" -type f -exec chmod 0644 {} +
    cd "$build_dir"
    mvn --batch-mode --no-transfer-progress clean verify
    install -D -m 0644 "target/chestcleaner-$CHESTCLEANER_VERSION.jar" \
      "/build/chestcleaner-$CHESTCLEANER_VERSION.jar"
  '
JAR="$BUILD_DIR/chestcleaner-$CHESTCLEANER_VERSION.jar"
EXPECTED="$(awk -F'|' '$1=="ChestCleaner"{print $5}' "$manifest")"
[[ "$EXPECTED" =~ ^[0-9a-f]{64}$ ]] || die 'ChestCleaner manifest entry must carry a real 64-character SHA-256'
[[ -f "$JAR" ]] || die 'build did not produce the expected jar'
[[ "$(sha256sum "$JAR" | cut -d' ' -f1)" == "$EXPECTED" ]] || die 'ChestCleaner artifact hash differs from the pinned manifest entry'
mkdir -p "$ROOT/artifacts"
cp -- "$JAR" "$ROOT/artifacts/ChestCleaner-$CHESTCLEANER_VERSION.jar"

printf 'Verified %s\n' "$ROOT/artifacts/ChestCleaner-$CHESTCLEANER_VERSION.jar"
