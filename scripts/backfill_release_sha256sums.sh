#!/usr/bin/env bash
# One-time backfill: attaches SHA256SUMS to published releases made before main.yml attested its
# builds (7.7.8-7.7.11). Their build-derived hashes are gone, because main.yml later replaced those
# versions' ios-v5/ zips, so each SHA256SUMS holds the hash recorded at release time: the
# checksum in Package.swift at the X.Y.Z tag of newrelic-ios-agent-spm. The script fails for a
# version unless the zip served from ios_agent/ has that hash.
#
# Run it before turning on immutable releases, which lock a published release's assets.
#
# Usage: scripts/backfill_release_sha256sums.sh <X.Y.Z>...
# Env:   GH_TOKEN  token with contents: write on this repo
#        DRY_RUN=1 run the checks and print the upload commands
set -euo pipefail

[[ $# -gt 0 ]] || { echo "usage: backfill_release_sha256sums.sh <X.Y.Z>..." >&2; exit 1; }
REPO="newrelic/newrelic-ios-agent"
SPM_REPO="newrelic/newrelic-ios-agent-spm"

run() {
  if [[ -n "${DRY_RUN:-}" ]]; then
    printf 'DRY_RUN:'; printf ' %q' "$@"; printf '\n'
  else
    "$@"
  fi
}

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

for VERSION in "$@"; do
  ZIP_NAME="NewRelic_XCFramework_Agent_$VERSION.zip"
  if gh release view "$VERSION" --repo "$REPO" --json assets --jq '.assets[].name' | grep -qx SHA256SUMS; then
    echo "$VERSION already has SHA256SUMS."
    continue
  fi

  RECORDED=$(gh api "repos/$SPM_REPO/contents/Package.swift?ref=refs/tags/$VERSION" --jq .content | base64 --decode \
    | sed -nE 's/.*checksum:[[:space:]]*"([0-9a-f]{64})".*/\1/p' | head -1)
  SERVED=$(curl -fsSL --retry 3 "https://download.newrelic.com/ios_agent/$ZIP_NAME" | shasum -a 256 | awk '{print $1}')
  if [[ -z "$RECORDED" || "$SERVED" != "$RECORDED" ]]; then
    echo "::error::ios_agent/$ZIP_NAME has sha256 $SERVED; $SPM_REPO Package.swift at $VERSION records '$RECORDED'."
    exit 1
  fi

  mkdir -p "$WORK/$VERSION"
  printf '%s  %s\n' "$RECORDED" "$ZIP_NAME" > "$WORK/$VERSION/SHA256SUMS"
  run gh release upload "$VERSION" "$WORK/$VERSION/SHA256SUMS" --repo "$REPO"
  echo "$VERSION: SHA256SUMS $RECORDED (matches the zip served from ios_agent/)."
done
