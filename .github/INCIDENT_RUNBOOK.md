# iOS agent release incident runbook

What to do when a published iOS agent release is bad or compromised, or a release credential leaks. The normal release flow, and the rule that tags are never moved, are in [RELEASING.md](RELEASING.md).

| Role | Who |
|---|---|
| Runbook owner | @cdillard-NewRelic, @mbruin-NR, @diegomtz5 |
| Fixed release approver | @cdillard-NewRelic, @mbruin-NR, @diegomtz5 |
| Backup approver | @cdillard-NewRelic, @mbruin-NR, @diegomtz5 |
| Security contact (bulletins) | `<SECURITY_CONTACT>` |
| Support contact | `<SUPPORT_CONTACT>` |
| S3 bucket owner (`nr-downloads-main`) | `<BUCKET_OWNER>` |

## 1. Triage

Start an incident channel and page the approvers. Then work out which case this is:

| Case | Who is exposed | Go to |
|---|---|---|
| A served zip doesn't match its `SHA256SUMS` or attestation | SPM users and podspec users with `:sha256` are protected: SPM and CocoaPods refuse a zip whose hash doesn't match, so installs fail rather than run it. Exposed: manual zip downloads, and CocoaPods trunk versions 7.7.11 and earlier, whose podspecs have no `:sha256`. | 2, 4 for whatever wrote the zip, 5 |
| A release contains bad or malicious code (broken build, compromised source or CI) | Everyone who resolved that version | 2, 3, 4 if CI or a credential was involved, 5 |
| A release credential leaked, with no bad release (yet) | Nobody yet | 4, then check for tags, S3 objects or attestations you didn't create |

To check a version yourself:

```sh
curl -fsSLO https://download.newrelic.com/ios_agent/NewRelic_XCFramework_Agent_X.Y.Z.zip
gh release download X.Y.Z --repo newrelic/newrelic-ios-agent --pattern SHA256SUMS
shasum -a 256 -c SHA256SUMS
gh attestation verify NewRelic_XCFramework_Agent_X.Y.Z.zip --repo newrelic/newrelic-ios-agent
```

Releases 7.7.11 and earlier have no attestation; for those, compare against the `checksum` in `Package.swift` at the tag in `newrelic-ios-agent-spm`.

## 2. Fixed release

**The fixed release is the next patch version of the latest release, and it ships everything on `develop` and `main`.** If 7.8.0 is the latest release, the fixed release is 7.8.1, whether the bad version is 7.8.0 or an older one such as 7.7.11. Only the latest minor line gets patches: there is no 7.7.12 once 7.8.0 is out, and users of an older line move up to the fixed release. If the bad version is older and the latest release doesn't have the problem, skip the fixed release and point users at the latest release (section 3).

SPM `from:` ranges, and `.upToNextMinor(from:)` ranges on the latest minor, pick up the fixed release. `.upToNextMinor(from:)` on an older minor doesn't, so those users have to change their requirement.

1. Back-merge `main` into `develop`, so `develop` holds everything that has shipped, including the release PR's `Package.swift` and podspec.
2. Branch from `develop`, fix the problem, and set `MARKETING_VERSION` in `Agent.xcodeproj` to the next patch version. If `develop` was already preparing that version, keep it. Open the PR to `develop`.
3. Everything on `develop` ships with the fix. Revert anything on `develop` that isn't ready to release.
4. Merge `develop` into `staging`. `main.yml` builds the `X.Y.Z-rc.N` zip; check the fix against it.
5. Open the PR from `staging` to `main`. The approvers review and approve it. On merge, the release gate builds, hashes and attests the zip.
6. Release it with steps 2–5 of [RELEASING.md](RELEASING.md#releasing-xyz): `prepareRelease.yml`, merge the PR, then `productionDeploy.yml` from the tag right away, then publish the release.

## 3. Rolling forward

Tags are never moved or deleted, and immutable releases block it anyway. A bad version is replaced, not removed:

1. Ship the fixed release (section 2), unless only an older minor line has the problem.
2. Edit the bad version's GitHub Release in this repo and in `newrelic-ios-agent-spm` so it starts with `Do not use X.Y.Z: <reason>. Use <fixed version>.` Release notes stay editable on immutable releases; only the tag and assets are locked.
3. If the zip itself is malicious, ask the bucket owner to remove `ios_agent/NewRelic_XCFramework_Agent_X.Y.Z.zip` and purge it from the CDN. Apps pinned to that version then fail to resolve it, which is what you want for a malicious build. This needs S3 Object Lock in governance mode (decision pending; see below).

How customers pick up the fix:

| Customer setup | What they do |
|---|---|
| SPM with `from:`, or `.upToNextMinor(from:)` on the latest minor | **File > Packages > Update to Latest Package Versions** (or `swift package update`), then commit `Package.resolved`. Until they update, `Package.resolved` keeps the bad version, and CI that resolves from `Package.resolved` keeps building it. |
| SPM with `.upToNextMinor(from:)` on an older minor | Change the requirement to the fix's minor, for example `.upToNextMinor(from: "7.8.1")`. |
| SPM with `exact:` | Change the version to the fix. |
| CocoaPods, podspec from the release tag | Change `X.Y.Z` in the `:podspec =>` URL, then `pod install`. |
| CocoaPods trunk (7.7.11 and earlier) | Trunk is read-only, so `pod trunk deprecate` doesn't work and the fix isn't on trunk. Move to SPM or to the podspec at the fixed tag (see the README). |
| Manual zip download | Download the fixed zip and check it against its `SHA256SUMS`. |

## 4. Revocation checklist

Revoke anything the incident may have exposed. Record who did each item, and when, in the incident channel.

| Credential | Where | How | Side effects |
|---|---|---|---|
| AWS role (`AWS_ROLE_ARN`, GitHub OIDC) | AWS IAM, trust pinned to the `s3-publish` environment | Revoke the role's active sessions; tighten or detach its trust policy until the cause is fixed. Delete any static access keys that still exist. | `main.yml` and `productionDeploy.yml` can't upload until it's restored |
| `SPM_PAT` (or the release GitHub App, once it exists) | Repo secret; the token owner's GitHub settings | Revoke the token (or the App's key), create a new one, update the secret | `productionDeploy.yml` can't push to `newrelic-ios-agent-spm` until updated |
| CocoaPods trunk | `pod trunk me`; the `NewRelicAgent` owner list | Run `pod trunk me clean-sessions` and remove owners who no longer need access (read-only trunk may refuse both). Delete the `COCOAPODS_TRUNK_TOKEN` secret; nothing uses it. | None: trunk takes no new versions |
| Apple Distribution certificate (`BUILD_CERTIFICATE_BASE64`, `P12_PASSWORD`) | Apple Developer account; repo secrets | **Revoke only if the private key is confirmed exposed**, and only after a fixed release signed with a new certificate has shipped. Otherwise create a new certificate and replace the secrets. | Revoking makes Xcode report the signature on every release signed with that certificate as invalid. Say so in the customer notice. |
| App Store Connect API key (`ASC_API_*`) and provisioning profiles | App Store Connect; repo secrets | Revoke the key, create a new one, update the secrets | NRTestApp archive and upload workflows stop until updated |
| `DOCS_WEBSITE_PAT` | Repo secret | Revoke, create a new one, update the secret | Docs release-note workflows stop until updated |
| Build provenance attestations | GitHub | Attestations can't be revoked. List the digests of any bad builds in the customer notice. | |

## 5. Customer notice

Send it through the security contact as a security bulletin. Give support the same text for their reply macro, put a short version at the top of the bad GitHub Release (section 3), and add the fixed version's entry to the docs release notes.

```text
Subject: New Relic iOS agent <bad version>: <one-line problem>

Affected:    iOS agent <bad version(s)>, installed via <SPM / CocoaPods / zip>
             Zip sha256: <digest(s) of the bad build(s)>
Impact:      <what the problem does and who is exposed>
Fixed in:    <fixed version>, released <date>
What to do:  Update to <fixed version>:
             - SPM: File > Packages > Update to Latest Package Versions, then commit Package.resolved
             - CocoaPods: point :podspec at the <fixed version> tag, then pod install
             - Zip: download <fixed version> and check it against its SHA256SUMS
Verify:      shasum -a 256 -c SHA256SUMS
             gh attestation verify NewRelic_XCFramework_Agent_<fixed version>.zip --repo newrelic/newrelic-ios-agent
<If the certificate was revoked: Xcode reports the signature on <versions> as invalid; update to <fixed version>.>
Contact:     <support path>
```

## Decisions

| Decision | Status |
|---|---|
| S3 Object Lock mode for `ios_agent/` and `ios-v5/`. Governance mode lets the bucket owner remove a malicious zip; compliance mode lets nobody remove it. | Pending; governance recommended. The bucket owner decides. |

## Exercises

The runbook is rehearsed at least once a year, and after any real incident.

**Scenario for the first tabletop:** a monitor reports that `ios_agent/NewRelic_XCFramework_Agent_<latest>.zip` doesn't match its `SHA256SUMS`, and the same day `SPM_PAT` turns up in a public gist. Walk sections 1–5: who is exposed, whether a fixed release is needed, what gets revoked and in what order, and the notice as it would be sent.

| Date | Participants | Scenario | What we learned | Follow-ups |
|---|---|---|---|---|
| | | | | |
