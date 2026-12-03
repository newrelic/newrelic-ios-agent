#!/usr/bin/env bash
# Checks that Package.swift at a commit describes the X.Y.Z release: its URL is the production zip
# ios_agent/NewRelic_XCFramework_Agent_X.Y.Z.zip and its checksum matches the zip at <zip-base>.
# The release is tagged before productionDeploy.yml copies the staging zip to ios_agent/, so the
# default <zip-base> is the staging location ios-v5/; the copy does not change the zip's bytes.
#
# Usage: scripts/check_release_package.sh <commit-sha> <X.Y.Z> [zip-base-url]
set -euo pipefail

SHA="${1:?usage: check_release_package.sh <commit-sha> <X.Y.Z> [zip-base-url]}"
VERSION="${2:?}"
ZIP_BASE="${3:-https://download.newrelic.com/ios-v5}"
ZIP_NAME="NewRelic_XCFramework_Agent_$VERSION.zip"

PACKAGE=$(git show "$SHA:Package.swift")
URL=$(sed -nE 's/.*url:[[:space:]]*"([^"]+)".*/\1/p' <<<"$PACKAGE" | head -1)
CHECKSUM=$(sed -nE 's/.*checksum:[[:space:]]*"([0-9a-f]{64})".*/\1/p' <<<"$PACKAGE" | head -1)
EXPECTED_URL="https://download.newrelic.com/ios_agent/$ZIP_NAME"
if [[ "$URL" != "$EXPECTED_URL" ]]; then
  echo "::error::Package.swift at $SHA points at '$URL', expected $EXPECTED_URL."
  exit 1
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
curl -fsSL --retry 3 -o "$WORK/agent.zip" "$ZIP_BASE/$ZIP_NAME"
ACTUAL=$(shasum -a 256 "$WORK/agent.zip" | awk '{print $1}')
if [[ "$ACTUAL" != "$CHECKSUM" ]]; then
  echo "::error::$ZIP_BASE/$ZIP_NAME has sha256 $ACTUAL; Package.swift at $SHA expects $CHECKSUM."
  exit 1
fi
echo "$ZIP_BASE/$ZIP_NAME matches the Package.swift checksum at ${SHA:0:8}."
