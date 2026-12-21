#!/usr/bin/env bash
# Promotes, tags and drafts a production release from the merge commit of its
# auto-production-release-X.Y.Z PR. Run by .github/workflows/tagRelease.yml on every push to main that
# changes NewRelicAgent.podspec or Package.swift; any other commit exits 0.
#
#   1. Checks Package.swift and the podspec at the commit (check_release_package.sh).
#   2. Copies the verified zip from ios-v5/ to ios_agent/ (promote_release_zip.sh). This comes before
#      the tag: Package.swift at the tag points at ios_agent/, and a client that resolves the tag while
#      that zip is missing makes the CDN cache a 404 for 4 hours.
#   3. Tags the commit X.Y.Z and opens a draft GitHub Release with a SHA256SUMS asset.
#
# A re-run finishes whatever an earlier run left undone. On a published release it checks SHA256SUMS,
# adds it when it's missing and the release isn't immutable, and fails otherwise.
#
# Usage: scripts/tag_release.sh <commit-sha>
# Env:   GH_TOKEN          token with contents: write on this repo
#        GITHUB_REPOSITORY owner/repo (default newrelic/newrelic-ios-agent)
#        AWS credentials   for promote_release_zip.sh
#        DRY_RUN=1         run the checks and print the promote, tag and release commands
set -euo pipefail

SHA=$(git rev-parse --verify "${1:?usage: tag_release.sh <commit-sha>}^{commit}")
REPO="${GITHUB_REPOSITORY:-newrelic/newrelic-ios-agent}"
SCRIPTS=$(dirname "$0")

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

# Releases on this tag, drafts included, one JSON object per line. The list endpoint is used because
# the by-tag endpoint can't see drafts. A failed lookup fails the script instead of reading as "none",
# which would open a second draft.
RELEASES=$(gh api --paginate "repos/$REPO/releases?per_page=100" \
  --jq ".[] | select(.tag_name == \"$VERSION\") | {draft, immutable: (.immutable // false), assets: [.assets[].name]}")
COUNT=$(grep -c . <<<"$RELEASES" || true)
if (( COUNT > 1 )); then
  echo "::error::$COUNT GitHub Releases use tag $VERSION. Delete the extra drafts, keeping the one to publish, and re-run."
  exit 1
fi
IS_DRAFT=""
if (( COUNT == 1 )); then
  IS_DRAFT=$(jq -r .draft <<<"$RELEASES")
fi

CHECKSUM=$(git show "$SHA:Package.swift" | sed -nE 's/.*checksum:[[:space:]]*"([0-9a-f]{64})".*/\1/p' | head -1)
ZIP_NAME="NewRelic_XCFramework_Agent_$VERSION.zip"
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
printf '%s  %s\n' "$CHECKSUM" "$ZIP_NAME" > "$WORK/SHA256SUMS"

if [[ "$IS_DRAFT" == "false" ]]; then
  if jq -e 'any(.assets[]; . == "SHA256SUMS")' <<<"$RELEASES" >/dev/null; then
    gh release download "$VERSION" --repo "$REPO" --pattern SHA256SUMS --output "$WORK/published"
    PUBLISHED=$(awk -v name="$ZIP_NAME" '{sub(/^\*/, "", $2)} $2 == name {print $1}' "$WORK/published")
    if [[ "$PUBLISHED" != "$CHECKSUM" ]]; then
      echo "::error::The published $VERSION release's SHA256SUMS lists '$PUBLISHED' for $ZIP_NAME; Package.swift at $SHA has checksum $CHECKSUM."
      exit 1
    fi
    echo "$VERSION is tagged at $SHA and its published release has SHA256SUMS ($CHECKSUM)."
    exit 0
  fi
  if [[ "$(jq -r .immutable <<<"$RELEASES")" == "true" ]]; then
    echo "::error::The $VERSION release was published without SHA256SUMS and is immutable, so the file can't be added. Ship the next patch version; see .github/RELEASING.md."
    exit 1
  fi
  echo "::warning::The $VERSION release was published without SHA256SUMS; adding it."
  bash "$SCRIPTS/check_release_package.sh" "$SHA" "$VERSION"
  if ! run gh release upload "$VERSION" "$WORK/SHA256SUMS" --repo "$REPO"; then
    echo "::error::Couldn't add SHA256SUMS to the published $VERSION release. If the release is immutable, ship the next patch version."
    exit 1
  fi
  echo "Added SHA256SUMS ($CHECKSUM) to the published $VERSION release."
  exit 0
fi

# The tag must describe the zip that's promoted to ios_agent/.
bash "$SCRIPTS/check_release_package.sh" "$SHA" "$VERSION"
run bash "$SCRIPTS/promote_release_zip.sh" "$VERSION" "$CHECKSUM"

if [[ -z "$TAGGED" ]]; then
  run git -c user.name="github-actions[bot]" -c user.email="41898282+github-actions[bot]@users.noreply.github.com" \
    tag -a "$VERSION" "$SHA" -m "New Relic iOS agent $VERSION"
  # A plain push of an existing tag name is rejected, so this never overwrites a tag.
  run git push origin "refs/tags/$VERSION"
else
  echo "$VERSION is already tagged at $SHA."
fi

PUBLISH_BY="Publish it within 24 hours of the tag: from 7.8.0 the CDN integrity monitor reports a release with no published SHA256SUMS after that."
if [[ -z "$IS_DRAFT" ]]; then
  # SHA256SUMS goes in the create call, so the draft never exists without it.
  run gh release create "$VERSION" "$WORK/SHA256SUMS" --repo "$REPO" --verify-tag --draft \
    --title "$VERSION" \
    --notes "Paste the $VERSION release notes here before publishing: https://docs.newrelic.com/docs/release-notes/mobile-release-notes/ios-release-notes/. $PUBLISH_BY"
else
  run gh release upload "$VERSION" "$WORK/SHA256SUMS" --repo "$REPO" --clobber
fi

echo "Promoted $ZIP_NAME, tagged $VERSION at $SHA and opened a draft release with SHA256SUMS ($CHECKSUM). Add the release notes. $PUBLISH_BY"
