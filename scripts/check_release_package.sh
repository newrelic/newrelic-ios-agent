#!/usr/bin/env bash
# Checks that Package.swift and NewRelicAgent.podspec at a commit describe the X.Y.Z release:
#   - both point at the production zip ios_agent/NewRelic_XCFramework_Agent_X.Y.Z.zip
#   - the podspec :sha256 equals the Package.swift checksum
#   - that checksum is the build-derived SHA-256 of the zip at <zip-base> (scripts/build_sha256.sh)
# This runs before the zip is promoted to ios_agent/, so the default <zip-base> is the staging
# location ios-v5/ on the S3 origin; the copy does not change the zip's bytes. Asking the CDN for a
# zip that isn't there yet would make it cache a 404 for 4 hours.
#
# Usage: scripts/check_release_package.sh <commit-sha> <X.Y.Z> [zip-base-url]
# Env:   GH_TOKEN  token that can read this repo's attestations
# Writes sha256=<checksum> to $GITHUB_OUTPUT when it is set.
set -euo pipefail

SHA="${1:?usage: check_release_package.sh <commit-sha> <X.Y.Z> [zip-base-url]}"
VERSION="${2:?}"
ZIP_BASE="${3:-https://nr-downloads-main.s3.amazonaws.com/ios-v5}"
ZIP_NAME="NewRelic_XCFramework_Agent_$VERSION.zip"
EXPECTED_URL="https://download.newrelic.com/ios_agent/$ZIP_NAME"

PACKAGE=$(git show "$SHA:Package.swift")
URL=$(sed -nE 's/.*url:[[:space:]]*"([^"]+)".*/\1/p' <<<"$PACKAGE" | head -1)
CHECKSUM=$(sed -nE 's/.*checksum:[[:space:]]*"([0-9a-f]{64})".*/\1/p' <<<"$PACKAGE" | head -1)
if [[ "$URL" != "$EXPECTED_URL" ]]; then
  echo "::error::Package.swift at $SHA points at '$URL', expected $EXPECTED_URL."
  exit 1
fi

PODSPEC=$(git show "$SHA:NewRelicAgent.podspec")
POD_URL=$(sed -nE 's/.*:http[[:space:]]*=>[[:space:]]*"([^"]+)".*/\1/p' <<<"$PODSPEC" | head -1)
POD_SHA256=$(sed -nE 's/.*:sha256[[:space:]]*=>[[:space:]]*"([0-9a-f]{64})".*/\1/p' <<<"$PODSPEC" | head -1)
if [[ "$POD_URL" != "$EXPECTED_URL" ]]; then
  echo "::error::NewRelicAgent.podspec at $SHA points at '$POD_URL', expected $EXPECTED_URL."
  exit 1
fi
if [[ "$POD_SHA256" != "$CHECKSUM" ]]; then
  echo "::error::NewRelicAgent.podspec at $SHA has :sha256 '$POD_SHA256'; Package.swift has checksum $CHECKSUM."
  exit 1
fi

BUILD_SHA256=$(bash "$(dirname "$0")/build_sha256.sh" "$VERSION" "$ZIP_BASE")
if [[ "$BUILD_SHA256" != "$CHECKSUM" ]]; then
  echo "::error::$ZIP_BASE/$ZIP_NAME has build-derived sha256 $BUILD_SHA256; Package.swift at $SHA expects $CHECKSUM."
  exit 1
fi
echo "sha256=$CHECKSUM" >> "${GITHUB_OUTPUT:-/dev/null}"
echo "Package.swift and NewRelicAgent.podspec at ${SHA:0:8} match the build-derived sha256 of $ZIP_BASE/$ZIP_NAME."
