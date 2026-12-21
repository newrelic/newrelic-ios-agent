#!/usr/bin/env bash
# Promotes NewRelic_XCFramework_Agent_X.Y.Z.zip from ios-v5/ to ios_agent/ in S3, given its
# build-derived sha256. tag_release.sh runs it before it pushes the X.Y.Z tag, because a client that
# resolves the tag fetches the ios_agent/ zip and the CDN caches a 404 for 4 hours. productionDeploy.yml
# runs it again, where it only checks what tagRelease.yml uploaded.
#
#   1. Downloads the staged object from S3 and fails unless its sha256 is <sha256>.
#   2. Uploads those verified bytes to ios_agent/ with If-None-Match: *, so S3 refuses the write when
#      the key exists. Only that refusal counts as "already there"; any other error fails the job.
#   3. Downloads the ios_agent/ object back from S3 and fails unless its sha256 is <sha256>. An object
#      that was already there with another hash fails here, since published builds are never replaced.
#
# Usage: scripts/promote_release_zip.sh <X.Y.Z> <sha256>
# Env:   S3_BUCKET  default nr-downloads-main; AWS credentials for it
#        Needs an AWS CLI v2 with put-object --if-none-match (August 2024 or later); an older one fails.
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
aws --version

aws s3 cp --only-show-errors "$STAGED" "$WORK/staged.zip"
ACTUAL=$(sha256_of "$WORK/staged.zip")
if [[ "$ACTUAL" != "$EXPECTED" ]]; then
  echo "::error::$STAGED has sha256 $ACTUAL; the build-derived sha256 is $EXPECTED. Not promoting."
  exit 1
fi
echo "$STAGED matches the build-derived sha256 $EXPECTED."

# binary/octet-stream is the content type ios_agent/ zips have always been served with.
if aws s3api put-object --bucket "$BUCKET" --key "ios_agent/$ZIP_NAME" --body "$WORK/staged.zip" \
    --content-type binary/octet-stream --if-none-match '*' >/dev/null 2>"$WORK/put.log"; then
  echo "Uploaded $PROD."
elif grep -q PreconditionFailed "$WORK/put.log"; then
  echo "$PROD already exists; checking it."
else
  echo "::error::Uploading $PROD failed:"
  cat "$WORK/put.log"
  exit 1
fi

aws s3 cp --only-show-errors "$PROD" "$WORK/prod.zip"
ACTUAL=$(sha256_of "$WORK/prod.zip")
if [[ "$ACTUAL" != "$EXPECTED" ]]; then
  echo "::error::$PROD has sha256 $ACTUAL; the build-derived sha256 is $EXPECTED. A published build is never replaced; ship the next patch version."
  exit 1
fi
echo "$PROD matches the build-derived sha256 $EXPECTED."
