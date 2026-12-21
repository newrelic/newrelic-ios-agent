#!/usr/bin/env bash
# Checks that a production workflow run was dispatched from the X.Y.Z release tag. Run by
# productionDeploy.yml before it publishes anything.
#
#   - the run's ref is refs/tags/X.Y.Z and X.Y.Z is the version input
#   - the tagged commit is on main
#   - Package.swift and the podspec at the tag carry the build-derived sha256 of the staging zip
#     (scripts/check_release_package.sh)
#
# Usage: scripts/verify_release_tag.sh <github-ref> <X.Y.Z>
# Env:   GH_TOKEN          token with contents: read on this repo
#        GITHUB_REPOSITORY owner/repo (default newrelic/newrelic-ios-agent)
# Writes sha256=<checksum> to $GITHUB_OUTPUT when it is set.
set -euo pipefail

REF="${1:?usage: verify_release_tag.sh <github-ref> <X.Y.Z>}"
VERSION="${2:?}"
REPO="${GITHUB_REPOSITORY:-newrelic/newrelic-ios-agent}"

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "::error::'$VERSION' is not a production version (X.Y.Z)."
  exit 1
fi
if [[ "$REF" != "refs/tags/$VERSION" ]]; then
  echo "::error::This run is from $REF. Run it from tag $VERSION (Use workflow from → Tags → $VERSION)."
  exit 1
fi

SHA=$(git rev-parse HEAD)
# "behind" or "identical": every commit in SHA is already in main.
STATUS=$(gh api "repos/$REPO/compare/main...$SHA" --jq .status)
if [[ "$STATUS" != "behind" && "$STATUS" != "identical" ]]; then
  echo "::error::Tag $VERSION points at ${SHA:0:8}, which is not on main (compare status: $STATUS)."
  exit 1
fi

bash "$(dirname "$0")/check_release_package.sh" "$SHA" "$VERSION"
echo "Tag $VERSION at ${SHA:0:8} is on main and matches the build-derived sha256 of the staging zip."
