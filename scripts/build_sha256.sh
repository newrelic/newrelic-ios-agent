#!/usr/bin/env bash
# Prints the build-derived SHA-256 of NewRelic_XCFramework_Agent_X.Y.Z.zip: the digest main.yml's
# DeployS3 job attested (actions/attest-build-provenance) for the zip it built on main.
#
# Downloads the zip from <zip-base> and fails unless those bytes carry a valid attestation signed by
# main.yml on refs/heads/main whose subject is that zip name. A zip replaced in S3 or on the CDN has
# no such attestation, so its hash is never accepted. The default <zip-base> is the S3 origin rather
# than download.newrelic.com: the bytes are trusted through the attestation, not the host, and S3
# doesn't cache a 404 the way the CDN does.
#
# Usage: scripts/build_sha256.sh <X.Y.Z> [zip-base-url]
# Env:   GH_TOKEN  token that can read this repo's attestations
#        ATTEST_REPO, ATTEST_SIGNER_WORKFLOW, ATTEST_SOURCE_REF, ATTEST_ZIP_NAME
#                  override the expected signer and file name; tests only
set -euo pipefail

VERSION="${1:?usage: build_sha256.sh <X.Y.Z> [zip-base-url]}"
ZIP_BASE="${2:-https://nr-downloads-main.s3.amazonaws.com/ios-v5}"
ZIP_NAME="${ATTEST_ZIP_NAME:-NewRelic_XCFramework_Agent_$VERSION.zip}"
REPO="${ATTEST_REPO:-newrelic/newrelic-ios-agent}"
SIGNER_WORKFLOW="${ATTEST_SIGNER_WORKFLOW:-$REPO/.github/workflows/main.yml}"
SOURCE_REF="${ATTEST_SOURCE_REF:-refs/heads/main}"

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
curl -fsSL --retry 3 -o "$WORK/$ZIP_NAME" "$ZIP_BASE/$ZIP_NAME"
DIGEST=$(shasum -a 256 "$WORK/$ZIP_NAME" | awk '{print $1}')

if ! gh attestation verify "$WORK/$ZIP_NAME" --repo "$REPO" --signer-workflow "$SIGNER_WORKFLOW" \
    --source-ref "$SOURCE_REF" --format json >"$WORK/attestations.json" 2>"$WORK/verify.log"; then
  echo "::error::$ZIP_BASE/$ZIP_NAME (sha256 $DIGEST) has no build provenance attestation from $SIGNER_WORKFLOW on $SOURCE_REF." >&2
  sed 's/^/  /' "$WORK/verify.log" >&2
  exit 1
fi

# One attestation can list several subjects; these bytes must be attested under this file name.
if ! jq -e --arg name "$ZIP_NAME" --arg digest "$DIGEST" \
    'any(.[].verificationResult.statement.subject[]; .name == $name and .digest.sha256 == $digest)' \
    "$WORK/attestations.json" >/dev/null; then
  echo "::error::$ZIP_BASE/$ZIP_NAME (sha256 $DIGEST) is attested, but not under the name $ZIP_NAME." >&2
  exit 1
fi

echo "Build-derived sha256 of $ZIP_NAME: $DIGEST (verified at $ZIP_BASE)." >&2
echo "$DIGEST"
