#!/usr/bin/env bash
# Writes the production Package.swift and NewRelicAgent.podspec for X.Y.Z at the repo root, for the
# auto-production-release-X.Y.Z PR that prepareRelease.yml opens. The SPM checksum comes from the
# staging zip in ios-v5/, which productionDeploy.yml later copies unchanged to ios_agent/.
#
# Usage: scripts/prepare_release.sh <X.Y.Z>
set -euo pipefail

VERSION="${1:?usage: prepare_release.sh <X.Y.Z>}"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "::error::'$VERSION' is not a production version (X.Y.Z)."
  exit 1
fi
cd "$(git rev-parse --show-toplevel)"

if git ls-remote --exit-code origin "refs/tags/$VERSION" >/dev/null; then
  echo "::error::Tag $VERSION already exists. Release tags are never moved; see .github/RELEASING.md."
  exit 1
fi

STAGING_URL="https://download.newrelic.com/ios-v5/NewRelic_XCFramework_Agent_$VERSION.zip"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
curl -fsSL --retry 3 -o "$WORK/agent.zip" "$STAGING_URL"
CHECKSUM=$(shasum -a 256 "$WORK/agent.zip" | awk '{print $1}')

sed -e "s/{{VERSION}}/$VERSION/g" -e "s/{{CHECKSUM}}/$CHECKSUM/g" \
  NewRelic-SwiftPackage/Package.swift.template > Package.swift
sed "s/X.XX/$VERSION/g" cocoapods/NewRelicAgent.podspec.template > NewRelicAgent.podspec

echo "Wrote Package.swift and NewRelicAgent.podspec for $VERSION (checksum $CHECKSUM from $STAGING_URL)."
