#!/usr/bin/env bash
# Tags a production release on the merge commit of its auto-production-release-X.Y.Z PR and
# opens a draft GitHub Release on that tag with a SHA256SUMS asset holding the build-derived hash.
# Run by .github/workflows/tagRelease.yml on every push to main that changes NewRelicAgent.podspec
# or Package.swift; any other commit exits 0. productionDeploy.yml is then run from the tag.
# A re-run on a tagged merge commit finishes the draft release; a published release is left as is.
#
# Usage: scripts/tag_release.sh <commit-sha>
# Env:   GH_TOKEN          token with contents: write on this repo
#        GITHUB_REPOSITORY owner/repo (default newrelic/newrelic-ios-agent)
#        DRY_RUN=1         run the checks and print the tag and release commands
set -euo pipefail

SHA=$(git rev-parse --verify "${1:?usage: tag_release.sh <commit-sha>}^{commit}")
REPO="${GITHUB_REPOSITORY:-newrelic/newrelic-ios-agent}"

run() {
  if [[ -n "${DRY_RUN:-}" ]]; then
    printf 'DRY_RUN:'; printf ' %q' "$@"; printf '\n'
  else
    "$@"
  fi
}

VERSION=$(git show "$SHA:NewRelicAgent.podspec" \
  | sed -nE 's/^[[:space:]]*s\.version[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p')

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "NewRelicAgent.podspec at $SHA has version '$VERSION', not a production version. Nothing to tag."
  exit 0
fi

# merge_commit_sha matches only the PR this commit merged, not PRs that contain the commit.
PR=$(gh api "repos/$REPO/commits/$SHA/pulls" \
  --jq ".[] | select(.merge_commit_sha == \"$SHA\" and .base.ref == \"main\" and .head.ref == \"auto-production-release-$VERSION\") | .number")
if [[ -z "$PR" ]]; then
  echo "$SHA is not the merge of auto-production-release-$VERSION into main. Nothing to tag."
  exit 0
fi
echo "$SHA merged #$PR (auto-production-release-$VERSION)."

# Prints the commit an existing tag points at, peeling annotated tags.
TAGGED=$(git ls-remote origin "refs/tags/$VERSION" "refs/tags/$VERSION^{}" \
  | awk '{c=$1} /\^\{\}$/ {p=$1} END {print (p ? p : c)}')
if [[ -n "$TAGGED" && "$TAGGED" != "$SHA" ]]; then
  echo "::error::Tag $VERSION already exists at $TAGGED, not at the release merge commit $SHA. Release tags are never moved; see .github/RELEASING.md."
  exit 1
fi

# Prints true or false, or nothing when the release doesn't exist.
IS_DRAFT=$(gh release view "$VERSION" --repo "$REPO" --json isDraft --jq .isDraft 2>/dev/null || true)
if [[ -n "$TAGGED" && "$IS_DRAFT" == "false" ]]; then
  echo "$VERSION is already tagged at $SHA and its release is published."
  exit 0
fi

# The tag must describe the zip productionDeploy.yml will copy from ios-v5/ to ios_agent/.
bash "$(dirname "$0")/check_release_package.sh" "$SHA" "$VERSION"
CHECKSUM=$(git show "$SHA:Package.swift" | sed -nE 's/.*checksum:[[:space:]]*"([0-9a-f]{64})".*/\1/p' | head -1)

if [[ -z "$TAGGED" ]]; then
  run git -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
    tag -a "$VERSION" "$SHA" -m "New Relic iOS agent $VERSION"
  # A plain push of an existing tag name is rejected, so this never overwrites a tag.
  run git push origin "refs/tags/$VERSION"
else
  echo "$VERSION is already tagged at $SHA."
fi

if [[ -z "$IS_DRAFT" ]]; then
  run gh release create "$VERSION" --repo "$REPO" --verify-tag --draft \
    --title "$VERSION" \
    --notes "Paste the $VERSION release notes here before publishing: https://docs.newrelic.com/docs/release-notes/mobile-release-notes/ios-release-notes/"
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
printf '%s  NewRelic_XCFramework_Agent_%s.zip\n' "$CHECKSUM" "$VERSION" > "$WORK/SHA256SUMS"
run gh release upload "$VERSION" "$WORK/SHA256SUMS" --repo "$REPO" --clobber

echo "Tagged $VERSION at $SHA and opened a draft release with SHA256SUMS ($CHECKSUM). Add the release notes and publish it."
