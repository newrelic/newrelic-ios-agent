# iOS agent CDN integrity monitor

`.github/workflows/cdn-integrity-monitor.yml` runs every 30 minutes. It hashes the iOS agent zips served
from `https://download.newrelic.com/` and from its S3 origin `https://nr-downloads-main.s3.amazonaws.com/`,
and compares them with the published hashes. Files are named by their path under those roots, such as
`ios_agent/NewRelic_XCFramework_Agent_7.7.11.zip`.

## Hash sources

Customers install the Swift package from either `newrelic/newrelic-ios-agent-spm` or
`newrelic/newrelic-ios-agent`, so the monitor reads both.

| Source | Covers |
| --- | --- |
| `Package.swift` at each release tag of `newrelic/newrelic-ios-agent-spm` | Every release from 7.1.0 |
| `Package.swift` at each release tag of `newrelic/newrelic-ios-agent` | Every release from 7.4.1 |
| `SHA256SUMS` attached to the GitHub Release in this repository | The zip that `Package.swift` at the same tag points at. Required from 7.8.0 |
| `spm-sha256sums.txt` | The files that `newrelic-ios-agent-spm` tags up to 7.7.11 point at |
| `agent-sha256sums.txt` | The files that `newrelic-ios-agent` tags up to 7.7.11 point at |
| `legacy-sha256sums.txt` | Files that published CocoaPods versions download and no `Package.swift` points at |

Each tag is a source of its own. A file listed by more than one source must have the same hash in each.

## Pinned files

`python3 .github/scripts/artifact_integrity_monitor.py pin` wrote the three files on 2026-11-30. It pinned a
file only when the CDN and S3 served identical bytes and, for packaged releases, those bytes matched the
tag's checksum. The pins show a file has not changed since that day, not that it was correct before it.

- `spm-sha256sums.txt` and `agent-sha256sums.txt` are the second source for releases before 7.8.0. A tag
  moved to a `Package.swift` with another file or checksum fails against its repo's file, even while the
  other repo still points at the pinned file. From 7.8.0 the second source is `SHA256SUMS`, so these files
  do not grow.
- `agent-sha256sums.txt` lists four release candidates under `ios-v5/`, because the `newrelic-ios-agent`
  tags 7.4.1, 7.4.2, 7.4.3, 7.4.5 and 7.7.4 point at them.
- `legacy-sha256sums.txt` is complete, because CocoaPods trunk is read-only. It includes 7.0.0, whose tags
  have no `Package.swift`, and 7.5.7 and 7.5.8, which have no release tag. 5.5.0 and 5.7.0 return 404 and
  are left out.

Archive `newrelic-ios-agent-spm` when it is retired, since an archived repo stays readable. To delete it
instead, first remove it from `PACKAGE_REPOS` and `PIN_FILES` in the script, and move the entries of
`spm-sha256sums.txt` that no other source lists into `legacy-sha256sums.txt`.

## Findings

Every run checks the 5 newest releases. The older files rotate so that each is checked once a day. A
manual run with `check_all` checks every file.

Each file is hashed from S3 first. The CDN caches a 404 for 4 hours and serves it to customers after the
upload, so it is not requested for a file S3 does not have, or for one S3 cannot be asked about while its
tag is under 3 hours old. A release is tagged before its zip is copied to `ios_agent/`, and its
`SHA256SUMS` stays on a draft release until someone publishes it. A tag's age is taken from when it was
created, and a lightweight tag's from its commit.

| Finding | Meaning | Reported as |
| --- | --- | --- |
| mismatch | The served bytes differ from the published hash, or the sources disagree | Failure |
| missing | A known file returns 403, 404 or 410, no tag of a repo points at a file pinned for it any more, or a release from 7.8.0 has no published `SHA256SUMS` listing its zip | Failure |
| unavailable | A check timed out or got a 5xx or network error, the published hashes could not be read, or a tag's age, which decides between pending and missing, could not be looked up | CheckError |
| pending | S3 does not have a zip whose tag is under 3 hours old, or a release from 7.8.0 with a tag under 24 hours old has no published `SHA256SUMS` | Run summary only |

If 7.8.0 ships without `SHA256SUMS`, raise the default of `--require-release-checksums-from` in the script.

## Events and alerts

Scheduled runs, and manual runs with `simulate_mismatch`, send events to a New Relic staging account.
Every event carries `monitor`, `runUrl`, `runId` and `repository`.

| Event | Sent when | Other attributes |
| --- | --- | --- |
| `IOSAgentCDNIntegrityFailure` | A run finds a mismatch or a missing file | `failureCount`, `failingFiles`, `failureSummary`, `simulated` |
| `IOSAgentCDNIntegrityCheckError` | A run has unavailable checks, or fails before reporting | `errorCount`, `errorSummary` |
| `IOSAgentCDNIntegrityHeartbeat` | A scheduled run finishes its checks, whatever it finds | |

Alert policy **iOS Agent CDN Integrity** groups alert events into one issue per condition, so a later run
that fails on other files joins the open issue. Its workflow notifies the iOS team's private Slack channel,
on activation and close, through the account-scoped Slack destination. That destination posts as the
New Relic - Staging app, which has to be added to the channel.

| Condition | Query | Signal | Threshold | Loss of signal |
| --- | --- | --- | --- | --- |
| CDN integrity check failed | `SELECT count(*) FROM IOSAgentCDNIntegrityFailure FACET failingFiles` | 1-minute window, event timer of 1 minute | Above 0 at least once in 1 minute | After 60 minutes, close open alert events |
| CDN integrity monitor stopped running | `SELECT count(*) FROM IOSAgentCDNIntegrityHeartbeat` | 1-minute window, event timer of 1 minute, gaps filled with 0 | Below 1 for at least 120 minutes | After 120 minutes, open a lost-signal alert event |
| CDN integrity checks keep failing | `SELECT count(*) FROM IOSAgentCDNIntegrityCheckError` | 120-minute window sliding by 30 minutes, cadence | Above 2 at least once in 30 minutes | After 120 minutes, close open alert events |

The event timer and cadence evaluate a window without waiting for later data, which arrives at most every
30 minutes. A failure issue closes through loss of signal an hour after the failures stop, and the
heartbeat condition's lost-signal event fires when heartbeats stop entirely.

Create the last two disabled. GitHub runs scheduled workflows only from the default branch, `main`, so
heartbeats start once this workflow reaches it. Enable the conditions when
`SELECT count(*) FROM IOSAgentCDNIntegrityHeartbeat SINCE 2 hours ago TIMESERIES` shows them arriving.

The `integrity-monitor` environment, which has no required reviewers and deploys from `main` only, holds two
secrets: `NR_ACCOUNT_ID`, the staging account the events go to, and `NR_INGEST_LICENSE_KEY`, an Ingest -
License key for that account.

## Running it locally

`GITHUB_TOKEN=$(gh auth token) python3 .github/scripts/artifact_integrity_monitor.py check --all` checks every
file and prints the findings. A run makes about 110 GitHub API requests, and without a token the API allows
60 an hour.

## Testing the alert

Run the workflow manually from `main` with `simulate_mismatch`. The newest file then fails the real
comparison, and a Failure event with `simulated: true` reaches New Relic. To run the test from another
branch, add that branch to the environment's deployment branches for the test.

To test the policy and the Slack workflow without a run, set `NR_ACCOUNT_ID` to the staging account and post
a Failure event with its ingest key:

```bash
printf 'Ingest key: '; read -rs NR_KEY; echo
curl -sS -X POST "https://staging-insights-collector.newrelic.com/v1/accounts/$NR_ACCOUNT_ID/events" \
  -H "Content-Type: application/json" -H "Api-Key: $NR_KEY" \
  --data '[{"eventType":"IOSAgentCDNIntegrityFailure","monitor":"ios-agent-cdn-integrity-monitor","failureCount":1,"failingFiles":"alert-test","failureSummary":"Manual alert test, not a real failure","simulated":true}]'
unset NR_KEY
```

Run the `read` line on its own, since a pasted block would give it the next line as the key. Close the
test issue before testing again, because a new event joins an open issue without a new notification.

## Not covered

- S3 writes made outside the release pipeline. Detecting them needs CloudTrail on the bucket, which
  Production Engineering owns.
- Pre-release tags such as `7.7.11-rc.3145` and `7.4.7-patched`, and the `ios-v5/` builds they point at.
  SPM installs one only when a project asks for that exact version.
- Objects under `ios_agent/` and `ios-v5/` that no hash source lists.
