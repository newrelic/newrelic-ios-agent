#!/usr/bin/env bash
# Promotes NewRelic_XCFramework_Agent_X.Y.Z.zip from ios-v5/ to ios_agent/ in S3. Run by
# productionDeploy.yml's deployS3Production job with the build-derived sha256 that
# verify_release_tag.sh read from the tag.
#
#   1. Downloads the staged object from S3 and fails unless its sha256 is <sha256>.
#   2. Uploads those verified bytes to ios_agent/, so nothing can change between check and copy.
#      An ios_agent/ object that already has <sha256> is kept (re-run); one with any other hash
#      fails the job, since published builds are never replaced.
#   3. Downloads the ios_agent/ object back from S3 and fails unless its sha256 is <sha256>.
#
# Usage: scripts/promote_release_zip.sh <X.Y.Z> <sha256>
# Env:   S3_BUCKET  default nr-downloads-main; AWS credentials for it
set -euo pipefail

VERSION="${1:?usage: promote_release_zip.sh <X.Y.Z> <sha256>}"
EXPECTED="${2:?}"
BUCKET="${S3_BUCKET:-nr-downloads-main}"
ZIP_NAME="NewRelic_XCFramework_Agent_$VERSION.zip"
STAGED="s3://$BUCKET/ios-v5/$ZIP_NAME"
PROD="s3://$BUCKET/ios_agent/$ZIP_NAME"

if [[ ! "$EXPECTED" =~ ^[0-9a-f]{64}$ ]]; then
  echo "::error::'$EXPECTED' is not a sha256."
  exit 1
fi

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }

aws s3 cp --only-show-errors "$STAGED" "$WORK/staged.zip"
ACTUAL=$(sha256_of "$WORK/staged.zip")
if [[ "$ACTUAL" != "$EXPECTED" ]]; then
  echo "::error::$STAGED has sha256 $ACTUAL; the build-derived sha256 is $EXPECTED. Not promoting."
  exit 1
fi
echo "$STAGED matches the build-derived sha256 $EXPECTED."

if aws s3api head-object --bucket "$BUCKET" --key "ios_agent/$ZIP_NAME" >/dev/null 2>&1; then
  echo "$PROD already exists; checking it."
else
  # The content type ios_agent/ zips have always been served with.
  aws s3 cp --only-show-errors "$WORK/staged.zip" "$PROD" --content-type binary/octet-stream
fi

aws s3 cp --only-show-errors "$PROD" "$WORK/prod.zip"
ACTUAL=$(sha256_of "$WORK/prod.zip")
if [[ "$ACTUAL" != "$EXPECTED" ]]; then
  echo "::error::$PROD has sha256 $ACTUAL; the build-derived sha256 is $EXPECTED. A published build is never replaced; ship the next patch version."
  exit 1
fi
echo "$PROD matches the build-derived sha256 $EXPECTED."
