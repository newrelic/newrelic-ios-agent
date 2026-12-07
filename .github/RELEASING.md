# Release tags and GitHub Releases

## Releasing X.Y.Z

Production deploys run from the release tag. The zip reaches `ios_agent/` before that tag is pushed, so the URL in `Package.swift` at the tag never points at a missing file. Every check compares against the zip's build-derived sha256 (see [The build-derived hash](#the-build-derived-hash)).

1. Merge the version bump to `main`. `main.yml` builds it, hashes and attests the zip, and uploads `ios-v5/NewRelic_XCFramework_Agent_X.Y.Z.zip`.
2. Run `prepareRelease.yml` on `main` with `version: X.Y.Z`. It opens the `auto-production-release-X.Y.Z` PR with the production `Package.swift` and `NewRelicAgent.podspec`, both carrying the build-derived sha256.
3. Merge the PR. `tagRelease.yml` copies the verified zip to `ios_agent/`, then tags the merge commit `X.Y.Z` and opens a draft GitHub Release with a `SHA256SUMS` asset.
4. Run `productionDeploy.yml` from the tag: `gh workflow run productionDeploy.yml --ref X.Y.Z -f version=X.Y.Z`. It refuses to run from a branch, from a tag that isn't on `main`, or when the hashes at the tag aren't the build-derived sha256 of the `ios-v5/` zip. It checks that `ios_agent/` holds the verified zip, checks what the CDN serves, and tags `newrelic-ios-agent-spm`.
5. Add the release notes to the draft release and publish it within 24 hours of the tag. The CDN integrity monitor can't see drafts, so from 7.8.0 it reports `SHA256SUMS` as missing once the tag is 24 hours old.

Scripts look up `ios-v5/` zips on the S3 origin (`https://nr-downloads-main.s3.amazonaws.com/ios-v5`), not on `download.newrelic.com`. The CDN caches a 404 for 4 hours, so asking it for a zip before the zip is uploaded would break the release for that long. If the CDN does serve a 404 for a zip that's in S3, purge that URL in Cloudflare.

## Who creates what

| Ref | Created by | Points at |
|---|---|---|
| `X.Y.Z-rc.N` tag, this repo | `main.yml` (`deployStagingSpecs`) | the staging release commit |
| `X.Y.Z` tag, `newrelic-ios-agent-spm` | `productionDeploy.yml` | the "Added build X.Y.Z" commit |
| `X.Y.Z` tag and draft GitHub Release, this repo | `tagRelease.yml` | the merge commit of the `auto-production-release-X.Y.Z` PR |

Release tags are created only by these workflows.

If `tagRelease.yml` fails, fix the cause and re-run it with `workflow_dispatch`, passing the merge commit as `sha`. It fails when:

- `X.Y.Z` is already tagged at another commit.
- The `Package.swift` or podspec URL isn't `ios_agent/NewRelic_XCFramework_Agent_X.Y.Z.zip`.
- The podspec `:sha256` and the `Package.swift` checksum differ.
- The `ios-v5/` zip has no build provenance attestation from `main.yml` on `main`, or its sha256 isn't the `Package.swift` checksum.
- `ios_agent/` already holds a zip with another hash, or the upload to `ios_agent/` fails.
- More than one GitHub Release uses the tag. Delete the extra drafts, keeping the one to publish.
- The release is published and its `SHA256SUMS` lists another hash, or it has no `SHA256SUMS` and is immutable. Ship the next patch version.

## The build-derived hash

`main.yml`'s `DeployS3` job hashes the zip it built and attests it with [`actions/attest-build-provenance`](https://github.com/actions/attest-build-provenance). The signed attestation records the zip name, its sha256, and the workflow, ref and commit that built it. Later workflows take a zip's hash only from that attestation (`scripts/build_sha256.sh`): a zip in S3 or on the CDN is accepted only if `gh attestation verify` passes for it with `main.yml` on `main` as the signer.

| Where | What | Written by |
|---|---|---|
| Attestation | zip name and sha256, signed | `main.yml` (`DeployS3`) |
| `Package.swift` at the `X.Y.Z` tag, both repos | SPM `checksum` | `prepareRelease.yml`; `productionDeploy.yml` copies it to `newrelic-ios-agent-spm` |
| `NewRelicAgent.podspec` at the `X.Y.Z` tag | `:sha256` of the `:http` source | `prepareRelease.yml` |
| `SHA256SUMS` on the GitHub Release | `<sha256>  NewRelic_XCFramework_Agent_X.Y.Z.zip` | `tagRelease.yml` |

Promotion (`scripts/promote_release_zip.sh`, run by `tagRelease.yml` and again by `productionDeploy.yml`) downloads the `ios-v5/` object, checks it against the hash, and uploads those same bytes to `ios_agent/`. The upload is conditional (`If-None-Match: *`), so S3 never replaces an existing `ios_agent/` object. Promotion fails if that object has a different hash.

The `SHA256SUMS` on the 7.7.8–7.7.11 releases come from `scripts/backfill_release_sha256sums.sh`. Their build-derived hashes are gone, because their `ios-v5/` zips were rebuilt after release, so those files hold the checksum recorded in `newrelic-ios-agent-spm` at release time, checked against the zip served from `ios_agent/`.

## CocoaPods

CocoaPods trunk has been read-only since 2 December 2026, so releases aren't pushed to trunk. The podspec for each release is `NewRelicAgent.podspec` at its `X.Y.Z` tag, and the README shows how to install from it.

## A published tag is permanent

Release tags in this repo and in `newrelic-ios-agent-spm` are never moved or deleted. Swift Package Manager resolves a version through its tag and records the tag's commit in each app's `Package.resolved`, so a moved tag breaks resolution for every app pinned to it.

When a release is bad:

1. Ship the fix as the next patch version.
2. Edit the bad version's GitHub Release in both repos so it starts with `Do not use X.Y.Z: <reason>. Use X.Y.Z+1.`

## Tags that differ from their release

| Tag | Points at | Effect |
|---|---|---|
| `7.7.4` | `00ce7744`, the #807 merge | `Package.swift` and `NewRelicAgent.podspec` there reference the staging zip `ios-v5/NewRelic_XCFramework_Agent_7.7.4-rc.2511.zip`. Resolve 7.7.4 from `newrelic-ios-agent-spm`. |
| `7.7.9` | `8dd35621`, the #945 merge | One commit after the released #943 merge. #945 changes the PLCrashReporter submodule URL and the `modular-crash-reporter-ios` submodule commit. |
