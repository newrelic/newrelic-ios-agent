# iOS agent CDN integrity monitor

`.github/workflows/cdn-integrity-monitor.yml` runs every 30 minutes. It hashes the iOS agent zips served
from `https://download.newrelic.com/ios_agent/` and from the S3 origin
`https://nr-downloads-main.s3.amazonaws.com/ios_agent/`, and compares them with the published hashes.

## Hash sources

| Source | Covers |
| --- | --- |
| `Package.swift` at each tag of `newrelic/newrelic-ios-agent-spm` | Every SPM release |
| `SHA256SUMS` attached to the GitHub Release in this repository | Every release from 7.8.0, where it is required |
| `spm-sha256sums.txt` | The 51 SPM releases up to 7.7.11 |
| `legacy-sha256sums.txt` | Files that published CocoaPods versions download and no SPM tag lists |

A file listed by more than one source must have the same hash in each.

## Pinned files

`python3 .github/scripts/artifact_integrity_monitor.py pin` wrote both files on 2026-11-30. It pinned a file
only when the CDN and S3 served identical bytes and, for SPM releases, those bytes matched the tag's
checksum. The pins show a file has not changed since that day, not that it was correct before it.

- `spm-sha256sums.txt` is the second source for releases before 7.8.0. A moved SPM tag whose
  `Package.swift` carries a new checksum fails against it. From 7.8.0 the second source is `SHA256SUMS`,
  so this file does not grow.
- `legacy-sha256sums.txt` is complete, because CocoaPods trunk is read-only. It includes 7.0.0, whose SPM
  tag has no `Package.swift`, and 7.5.7 and 7.5.8, which have no SPM tag. 5.5.0 and 5.7.0 return 404 and
  are left out.

## Findings

Every run checks the 5 newest releases. The older files rotate so that each is checked once a day. A
manual run with `check_all` checks every file.

| Finding | Meaning | Reported as |
| --- | --- | --- |
| mismatch | The served bytes differ from the published hash, or the sources disagree | Failure |
| missing | A known file returns 403, 404 or 410, or a release from 7.8.0 has no `SHA256SUMS` | Failure |
| unavailable | A check timed out or got a 5xx or network error, or the published hashes could not be read | CheckError |
| pending | A release from 7.8.0 whose SPM tag is under 3 hours old has no `SHA256SUMS` yet | Run summary only |

If 7.8.0 ships without `SHA256SUMS`, raise the default of `--require-release-checksums-from` in the script.

## Events and alerts

Scheduled runs, and manual runs with `simulate_mismatch`, send events to a New Relic staging account.
Every event carries `monitor`, `runUrl`, `runId` and `repository`.

| Event | Sent when | Other attributes |
| --- | --- | --- |
| `IOSAgentCDNIntegrityFailure` | A run finds a mismatch or a missing file | `failureCount`, `failingFiles`, `failureSummary`, `simulated` |
| `IOSAgentCDNIntegrityCheckError` | A run has unavailable checks, or fails before reporting | `errorCount`, `errorSummary` |
| `IOSAgentCDNIntegrityHeartbeat` | A scheduled run passes | |

Alert policy **iOS Agent CDN Integrity**, notifying the iOS team's Slack channel through a webhook destination:

| Condition | Query | Threshold |
| --- | --- | --- |
| CDN integrity check failed | `SELECT count(*) FROM IOSAgentCDNIntegrityFailure FACET failingFiles` | Above 0 at least once in 1 minute |
| CDN integrity monitor stopped running | `SELECT count(*) FROM IOSAgentCDNIntegrityHeartbeat` | Below 1 for 120 minutes, gap filling static 0 |
| CDN integrity checks keep failing | `SELECT count(*) FROM IOSAgentCDNIntegrityCheckError` | Above 2 in a 120-minute sliding window |

Create the last two disabled. GitHub runs scheduled workflows only from the default branch, `main`, so
heartbeats start once this workflow reaches it. Enable the conditions when
`SELECT count(*) FROM IOSAgentCDNIntegrityHeartbeat SINCE 2 hours ago TIMESERIES` shows them arriving.

The `integrity-monitor` environment, which has no required reviewers and deploys from `main` only, holds two
secrets: `NR_ACCOUNT_ID`, the staging account the events go to, and `NR_INGEST_LICENSE_KEY`, an Ingest -
License key for that account.

## Running it locally

`GITHUB_TOKEN=$(gh auth token) python3 .github/scripts/artifact_integrity_monitor.py check --all` checks every
file and prints the findings. Without a token, the GitHub API allows 60 requests an hour, about one run.

## Testing the alert

Run the workflow manually from `main` with `simulate_mismatch`. The newest file then fails the real
comparison, and a Failure event with `simulated: true` reaches New Relic. To run the test from another
branch, add that branch to the environment's deployment branches for the test.

## Not covered

- S3 writes made outside the release pipeline. Detecting them needs CloudTrail on the bucket, which
  Production Engineering owns.
- Staging builds under `ios-v5/`.
- Objects under `ios_agent/` that no hash source lists.
