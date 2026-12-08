#!/usr/bin/env bash
# Writes the production Package.swift and NewRelicAgent.podspec for X.Y.Z at the repo root, for the
# auto-production-release-X.Y.Z PR that prepareRelease.yml opens. The SPM checksum and podspec
# :sha256 are the build-derived hash of the staging zip in ios-v5/ (scripts/build_sha256.sh), which
# tagRelease.yml later copies unchanged to ios_agent/.
#
# Usage: scripts/prepare_release.sh <X.Y.Z> [zip-base-url]
# Env:   GH_TOKEN  token that can read this repo's attestations
set -euo pipefail

VERSION="${1:?usage: prepare_release.sh <X.Y.Z> [zip-base-url]}"
ZIP_BASE="${2:-https://nr-downloads-main.s3.amazonaws.com/ios-v5}"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "::error::'$VERSION' is not a production version (X.Y.Z)."
  exit 1
fi
cd "$(git rev-parse --show-toplevel)"

if git ls-remote --exit-code origin "refs/tags/$VERSION" >/dev/null; then
  echo "::error::Tag $VERSION already exists. Release tags are never moved; see .github/RELEASING.md."
  exit 1
fi

CHECKSUM=$(bash scripts/build_sha256.sh "$VERSION" "$ZIP_BASE")

sed -e "s/{{VERSION}}/$VERSION/g" -e "s/{{CHECKSUM}}/$CHECKSUM/g" \
  NewRelic-SwiftPackage/Package.swift.template > Package.swift
sed -e "s/X.XX/$VERSION/g" -e "s/{{CHECKSUM}}/$CHECKSUM/g" \
  cocoapods/NewRelicAgent.podspec.template > NewRelicAgent.podspec

echo "Wrote Package.swift and NewRelicAgent.podspec for $VERSION with build-derived sha256 $CHECKSUM."
