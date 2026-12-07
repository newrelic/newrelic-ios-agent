#!/usr/bin/env python3
"""Checks that the iOS agent zips served from download.newrelic.com and its S3 origin
match their published SHA-256 hashes.

Uses only the Python standard library, so CI installs nothing. See .github/integrity/README.md.
"""

import argparse
import base64
import hashlib
import http.client
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone

CDN_ROOT = "https://download.newrelic.com/"
S3_ROOT = "https://nr-downloads-main.s3.amazonaws.com/"
# ios-v5 holds staging builds, and some newrelic-ios-agent release tags point there.
FOLDERS = ("ios_agent", "ios-v5")
USER_AGENT = "newrelic-ios-agent-artifact-integrity-monitor"
_MISSING_STATUSES = {403, 404, 410}
GITHUB_API = "https://api.github.com"
# Customers install the Swift package from either repo.
PACKAGE_REPOS = {"spm": "newrelic/newrelic-ios-agent-spm", "agent": "newrelic/newrelic-ios-agent"}
AGENT_REPO = PACKAGE_REPOS["agent"]
PIN_FILES = {"spm": "spm-sha256sums.txt", "agent": "agent-sha256sums.txt", "legacy": "legacy-sha256sums.txt"}
SHA256SUMS = "SHA256SUMS"
COCOAPODS_CDN = "https://cdn.cocoapods.org"
POD = "NewRelicAgent"

_VERSION = re.compile(r"\d+(?:\.\d+)+")
_FILE_VERSION = re.compile(r"_(\d+(?:\.\d+)+)\.zip$")
_BINARY_TARGET = re.compile(
    r'\.binaryTarget\s*\(.*?url:\s*"([^"]+)"\s*,\s*checksum:\s*"([0-9A-Fa-f]{64})"',
    re.DOTALL,
)
_SUMS_LINE = re.compile(r"^([0-9A-Fa-f]{64}) [ *](\S+)$")


def parse_version(text):
    """Returns the version as a tuple of ints, or None if text is not a plain release version."""
    if not _VERSION.fullmatch(text):
        return None
    return tuple(int(part) for part in text.split("."))


def version_from_file_name(name):
    match = _FILE_VERSION.search(name)
    return parse_version(match.group(1)) if match else None


def parse_package_swift(text):
    """Returns (url, checksum) of the binary target, or None if the manifest has none."""
    match = _BINARY_TARGET.search(text)
    if not match:
        return None
    return match.group(1), match.group(2).lower()


def path_from_url(url):
    """Returns the path under CDN_ROOT, such as ios_agent/<zip>, if url names a file directly
    inside one of FOLDERS, else None."""
    if not url.startswith(CDN_ROOT):
        return None
    folder, _, name = url[len(CDN_ROOT):].partition("/")
    return f"{folder}/{name}" if folder in FOLDERS and name and "/" not in name else None


def parse_sha256sums(text):
    """Parses `sha256sum` output into {file name: hash}. Raises ValueError on a bad line."""
    sums = {}
    for number, line in enumerate(text.splitlines(), start=1):
        if not line.strip():
            continue
        match = _SUMS_LINE.match(line)
        if not match:
            raise ValueError(f"line {number} is not '<sha256>  <file>'")
        digest, name = match.group(1).lower(), match.group(2)
        if sums.get(name, digest) != digest:
            raise ValueError(f"{name} is listed twice with different hashes")
        sums[name] = digest
    return sums


@dataclass
class Finding:
    # mismatch and missing are failures; unavailable means a check could not complete;
    # pending is informational (a new release whose zip or SHA256SUMS may not be published yet).
    kind: str
    file: str
    where: str
    detail: str


@dataclass
class Expectation:
    file: str
    version: tuple
    hashes: dict = field(default_factory=dict)  # source name, such as "agent 7.7.11" or "pinned agent" -> sha256
    tags: list = field(default_factory=list)  # (repo key, tag) whose Package.swift points at this file


def young_tag(tags, tag_time, now, grace):
    """Returns the first (repo key, tag) of tags created less than grace ago, or None.
    tag_time(repo key, tag) returns when a tag was created, or raises FetchError. When no tag is
    young and one could not be dated, this raises that error, since the missing tag may be young."""
    unknown = None
    for key, tag in tags:
        try:
            if now - tag_time(key, tag) < grace:
                return key, tag
        except FetchError as error:
            unknown = error
    if unknown:
        raise unknown
    return None


def build_expectations(packages, release_sums, pins, require_release_from, tag_time, now, grace):
    """Merges every hash source into one Expectation per served file, keyed by its path under CDN_ROOT.

    packages: {repo key: {tag: (url, checksum)}} from Package.swift at each tag of PACKAGE_REPOS.
    release_sums: {tag: {file name: sha256}} from each GitHub Release's SHA256SUMS. A line counts
    only for the file that Package.swift at the same tag points at.
    pins: {repo key or "legacy": {path: sha256}} from the files checked into this repo. A file
    pinned for a repo must still be what one of that repo's tags points at.
    Releases from require_release_from onward must have a SHA256SUMS listing their zip, unless a
    tag for them is younger than grace (see young_tag).
    """
    expectations = {}
    findings = []

    def expect(path, version, source, digest):
        entry = expectations.setdefault(path, Expectation(path, version))
        entry.hashes[source] = digest

    listed = {key: set() for key in packages}
    tagged = {}  # (tag, path) -> repo keys whose Package.swift at that tag points at path
    for key, tags in sorted(packages.items()):
        for tag, (url, checksum) in sorted(tags.items()):
            path = path_from_url(url)
            if path is None:
                findings.append(Finding("mismatch", tag, key,
                                        f"Package.swift in {PACKAGE_REPOS[key]} points at {url}, outside {CDN_ROOT}{{{','.join(FOLDERS)}}}/"))
                continue
            listed[key].add(path)
            expect(path, parse_version(tag), f"{key} {tag}", checksum)
            expectations[path].tags.append((key, tag))
            tagged.setdefault((tag, path), []).append(key)

    for (tag, path), keys in sorted(tagged.items()):
        name = path.rsplit("/", 1)[1]
        version = parse_version(tag)
        sums = release_sums.get(tag)
        if sums is not None and name in sums:
            expect(path, version, "release", sums[name])
        elif version is None or version < require_release_from:
            continue
        elif sums is not None:
            findings.append(Finding("missing", path, "release", f"SHA256SUMS on release {tag} does not list {name}"))
        else:
            try:
                young = young_tag([(key, tag) for key in keys], tag_time, now, grace)
            except FetchError as error:
                findings.append(Finding("unavailable", path, "release",
                                        f"release {tag} has no SHA256SUMS, and when it was tagged could not be looked up: {error.reason}"))
                continue
            kind, detail = ("pending", "has no SHA256SUMS yet") if young else ("missing", "has no SHA256SUMS")
            findings.append(Finding(kind, path, "release", f"release {tag} {detail}"))

    for key, pinned in sorted(pins.items()):
        for path, digest in sorted(pinned.items()):
            if key != "legacy" and path not in listed.get(key, ()):
                findings.append(Finding("missing", path, key,
                                        f"no tag in {PACKAGE_REPOS.get(key, key)} points at this pinned file any more"))
            expect(path, version_from_file_name(path), f"pinned {key}", digest)

    for entry in expectations.values():
        if len(set(entry.hashes.values())) > 1:
            listed = ", ".join(f"{source} {digest}" for source, digest in sorted(entry.hashes.items()))
            findings.append(Finding("mismatch", entry.file, "sources", f"hash sources disagree: {listed}"))

    return expectations, findings


def _bucket(name, slots):
    # Stable across runs and releases, so adding a release does not reshuffle the rotation.
    return int(hashlib.sha256(name.encode()).hexdigest()[:8], 16) % slots


def select_files(expectations, newest, slot, slots, check_all=False):
    """Returns the newest releases plus the older files whose rotation bucket is slot."""
    ordered = sorted(expectations.values(), key=lambda e: (e.version or (), e.file), reverse=True)
    names = [entry.file for entry in ordered]
    if check_all:
        return names
    return names[:newest] + [name for name in names[newest:] if _bucket(name, slots) == slot]


def rotation_slot(now, slots, period_minutes=30):
    """With 48 slots of 30 minutes, every older file is checked once per UTC day."""
    return int(now.timestamp() // (period_minutes * 60)) % slots


class FetchError(Exception):
    def __init__(self, kind, reason, status=None):
        super().__init__(reason)
        self.kind = kind  # "missing" or "unavailable"
        self.reason = reason
        self.status = status  # HTTP status, if the server answered


def _request(url, headers, read, opener, sleep, retries, timeout):
    """403/404/410 raise FetchError("missing") at once. Other HTTP and network errors are
    retried, then raise FetchError("unavailable")."""
    attempt = 0
    while True:
        status = None
        try:
            request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, **headers})
            with opener(request, timeout=timeout) as response:
                return read(response)
        except urllib.error.HTTPError as error:  # before OSError: HTTPError is a subclass
            if error.code in _MISSING_STATUSES:
                raise FetchError("missing", f"HTTP {error.code}", status=error.code) from None
            status, reason = error.code, f"HTTP {error.code}"
        except (OSError, http.client.HTTPException) as error:
            reason = str(getattr(error, "reason", error)) or type(error).__name__
        if attempt >= retries:
            raise FetchError("unavailable", reason, status=status)
        attempt += 1
        sleep(10)


def _sha256_of(response):
    digest = hashlib.sha256()
    for chunk in iter(lambda: response.read(1 << 20), b""):
        digest.update(chunk)
    return digest.hexdigest()


def fetch_sha256(url, opener=urllib.request.urlopen, sleep=time.sleep, retries=1, timeout=120):
    """Streams url and returns the SHA-256 of its body."""
    return _request(url, {}, _sha256_of, opener, sleep, retries, timeout)


def make_get(token, opener=urllib.request.urlopen, sleep=time.sleep, retries=1, timeout=60):
    """Returns get(url) -> bytes. The token goes only to the GitHub API: urllib keeps headers
    across redirects, and release downloads redirect to another host."""
    def get(url):
        headers = {}
        if token and url.startswith(GITHUB_API + "/"):
            headers = {"Authorization": f"Bearer {token}", "Accept": "application/vnd.github+json"}
        return _request(url, headers, lambda response: response.read(), opener, sleep, retries, timeout)
    return get


def check_served(expectation, fetch, is_new=lambda expectation: None):
    """Hashes the file from the S3 origin, then the CDN, and compares it with every known hash.

    is_new(expectation) returns why the file may not be uploaded yet, or None, and raises
    FetchError when it cannot tell. The CDN caches a 404 for hours and serves it to customers
    after the upload, so it is not requested for a file the origin does not have, or for one the
    origin cannot be asked about while it may be new. A file the origin does not have is pending
    while it is new and missing otherwise.
    """
    findings = []
    expected = sorted(set(expectation.hashes.values()))
    for where, root in (("s3", S3_ROOT), ("cdn", CDN_ROOT)):
        url = root + expectation.file
        try:
            served = fetch(url)
        except FetchError as error:
            detail = f"{url}: {error.reason}"
            if where == "s3":
                try:
                    reason = is_new(expectation)
                    kind = ("pending" if reason else "missing") if error.kind == "missing" else "unavailable"
                except FetchError as lookup:
                    reason, kind = f"when it was tagged could not be looked up: {lookup.reason}", "unavailable"
                if error.kind == "missing" or reason:
                    findings.append(Finding(kind, expectation.file, where,
                                            "; ".join(filter(None, (detail, reason, "the CDN is not requested")))))
                    break
            findings.append(Finding(error.kind, expectation.file, where, detail))
            continue
        if served not in expected:
            findings.append(
                Finding("mismatch", expectation.file, where, f"{url} serves {served}, expected {' or '.join(expected)}")
            )
    return findings


FAILURE_KINDS = ("mismatch", "missing")
ERROR_KINDS = ("unavailable",)
MONITOR = "ios-agent-cdn-integrity-monitor"


def _describe(findings, kinds):
    """Returns ("<n> <kind>, ...; files: <files>", "<files>"), or ("none", "none")."""
    if not findings:
        return "none", "none"
    counts = ", ".join(
        f"{sum(1 for f in findings if f.kind == kind)} {kind}" for kind in kinds if any(f.kind == kind for f in findings)
    )
    files = ", ".join(sorted({f.file for f in findings}))
    return f"{counts}; files: {files}", files


def summarize(findings, simulated=False):
    """Returns the monitor job's outputs. Values are strings, and never empty, because
    New Relic alert conditions facet on them."""
    failures = [f for f in findings if f.kind in FAILURE_KINDS]
    errors = [f for f in findings if f.kind in ERROR_KINDS]
    failure_summary, failing_files = _describe(failures, FAILURE_KINDS)
    error_summary, _ = _describe(errors, ERROR_KINDS)
    if simulated and failures:
        failure_summary = "SIMULATED: " + failure_summary
    return {
        "failure_count": str(len(failures)),
        "error_count": str(len(errors)),
        "failing_files": failing_files,
        "failure_summary": failure_summary,
        "error_summary": error_summary,
        "simulated": "true" if simulated else "false",
    }


def build_events(monitor_result, outputs, run):
    """Returns the New Relic events for a finished monitor job.

    monitor_result is the job's result (success, failure, cancelled). outputs are the job's
    outputs from summarize(); they are empty if the job failed before reporting. A run that
    reported sends a heartbeat whatever it found, so the heartbeat stops only when the monitor
    does. A simulated run sends none, so the heartbeat reflects the schedule alone.
    """
    common = {"monitor": MONITOR, **run}
    heartbeat = {"eventType": "IOSAgentCDNIntegrityHeartbeat", **common}
    if monitor_result == "success":
        return [heartbeat]
    failure_count = int(outputs.get("failure_count") or 0)
    error_count = int(outputs.get("error_count") or 0)
    events = []
    if failure_count:
        events.append({
            "eventType": "IOSAgentCDNIntegrityFailure", **common,
            "failureCount": failure_count,
            "failingFiles": outputs.get("failing_files") or "none",
            "failureSummary": outputs.get("failure_summary") or "none",
            "simulated": outputs.get("simulated") == "true",
        })
    if error_count:
        events.append({
            "eventType": "IOSAgentCDNIntegrityCheckError", **common,
            "errorCount": error_count,
            "errorSummary": outputs.get("error_summary") or "none",
        })
    if not events:
        events.append({
            "eventType": "IOSAgentCDNIntegrityCheckError", **common,
            "errorCount": 0,
            "errorSummary": f"the monitor job ended with '{monitor_result}' before reporting",
        })
    elif outputs.get("simulated") != "true":
        events.append(heartbeat)
    return events


def _sorted_by_version(names):
    return sorted(names, key=lambda name: (version_from_file_name(name) or (), name))


def format_sha256sums(sums):
    """Formats {file: sha256} as `sha256sum` output, oldest version first."""
    return "".join(f"{sums[name]}  {name}\n" for name in _sorted_by_version(sums))


# Loaders. Each takes get(url) -> bytes, which raises FetchError, so tests can serve fixtures.

def github_list(get, path, per_page=100):
    items, page = [], 1
    while True:
        batch = json.loads(get(f"{GITHUB_API}{path}?per_page={per_page}&page={page}"))
        items += batch
        if len(batch) < per_page:
            return items
        page += 1


def load_packages(get, repo):
    """Returns ({tag: (url, checksum)}, [release tags whose Package.swift has no binary target]).
    Pre-release tags are skipped."""
    packages, without_manifest = {}, []
    for entry in github_list(get, f"/repos/{repo}/tags"):
        tag = entry["name"]
        if parse_version(tag) is None:
            continue
        try:
            # Unauthenticated raw downloads are rate-limited per IP, and runners share IPs;
            # this API call carries the token.
            manifest = json.loads(get(f"{GITHUB_API}/repos/{repo}/contents/Package.swift?ref=refs/tags/{tag}"))
            text = base64.b64decode(manifest["content"]).decode()
        except FetchError as error:
            if error.status != 404:  # a 403 or 429 is not proof the tag has no manifest
                raise
            without_manifest.append(tag)
            continue
        target = parse_package_swift(text)
        if target is None:
            without_manifest.append(tag)
        else:
            packages[tag] = target
    return packages, without_manifest


def load_release_sums(get):
    """Returns ({tag: {file: sha256}}, findings) for published releases that attach SHA256SUMS."""
    sums, findings = {}, []
    for release in github_list(get, f"/repos/{AGENT_REPO}/releases"):
        tag = release["tag_name"]
        if release.get("draft") or release.get("prerelease") or parse_version(tag) is None:
            continue
        asset = next((a for a in release.get("assets", []) if a["name"] == SHA256SUMS), None)
        if asset is None:
            continue
        try:
            text = get(asset["browser_download_url"]).decode()
        except FetchError as error:
            if error.status not in (404, 410):
                raise
            findings.append(Finding("missing", tag, "release", f"SHA256SUMS on release {tag} returns {error.reason}"))
            continue
        try:
            sums[tag] = parse_sha256sums(text)
        except ValueError as error:
            findings.append(Finding("mismatch", tag, "release", f"SHA256SUMS on release {tag} is malformed: {error}"))
    return sums, findings


def tag_time(get, repo, tag):
    """Returns when the tag was created, and raises FetchError if that cannot be looked up. An
    annotated tag records it. A lightweight tag does not, so it gets its commit's date."""
    try:
        target = json.loads(get(f"{GITHUB_API}/repos/{repo}/git/ref/tags/{tag}"))["object"]
        if target["type"] == "tag":
            date = json.loads(get(f"{GITHUB_API}/repos/{repo}/git/tags/{target['sha']}"))["tagger"]["date"]
        else:
            date = json.loads(get(f"{GITHUB_API}/repos/{repo}/git/commits/{target['sha']}"))["committer"]["date"]
        return datetime.fromisoformat(date.replace("Z", "+00:00"))
    except (KeyError, TypeError, ValueError) as error:
        raise FetchError("unavailable", f"unexpected response for tag {tag} of {repo}: {error!r}") from None


def cocoapods_shard(pod):
    prefix = hashlib.md5(pod.encode()).hexdigest()[:3]
    return tuple(prefix)


def parse_pod_versions(listing, pod):
    for line in listing.splitlines():
        name, *versions = line.strip().split("/")
        if name == pod:
            return versions
    return []


def load_legacy_files(get, packaged):
    """Returns the paths that published CocoaPods versions download and no Package.swift points at."""
    shard = cocoapods_shard(POD)
    listing = get(f"{COCOAPODS_CDN}/all_pods_versions_{'_'.join(shard)}.txt").decode()
    files = set()
    for version in parse_pod_versions(listing, POD):
        spec = json.loads(get(f"{COCOAPODS_CDN}/Specs/{'/'.join(shard)}/{POD}/{version}/{POD}.podspec.json"))
        source = spec.get("source", {})
        path = path_from_url(source.get("http", ""))
        if path is None:
            raise ValueError(f"{POD} {version} downloads from {source}, outside the download folders")
        if path not in packaged:
            files.add(path)
    return _sorted_by_version(files)


@dataclass
class CheckResult:
    exit_code: int
    outputs: dict
    findings: list
    checked: list
    notes: list


def run_check(get, fetch, pins, now, newest=5, slots=48, check_all=False, simulate_mismatch=False,
              require_release_from=(7, 8, 0), upload_grace=timedelta(hours=3), release_grace=timedelta(hours=24)):
    """Runs one monitor pass. pins is {key of PIN_FILES: {path: sha256}}. With simulate_mismatch,
    the newest file's expected hash is replaced by a wrong one, so the real comparison fails and
    the alert path can be tested end to end.

    A release is tagged before its zip is copied to ios_agent/, so a zip the origin does not have
    is pending for upload_grace after its tag. SHA256SUMS sits on a draft release until someone
    publishes it, so a missing one is pending for release_grace.
    """
    notes = []
    packages = {}
    try:
        for key, repo in PACKAGE_REPOS.items():
            packages[key], without_manifest = load_packages(get, repo)
            if without_manifest:
                notes.append(f"{repo} tags without a binary target, skipped: {', '.join(without_manifest)}")
        release_sums, findings = load_release_sums(get)
    except FetchError as error:
        findings = [Finding("unavailable", "hash sources", "github", f"could not read the published hashes: {error.reason}")]
        return CheckResult(1, summarize(findings, simulated=simulate_mismatch), findings, [], notes)

    times = {}  # (repo key, tag) -> when it was created, or the FetchError looking it up raised

    def released(key, tag):
        if (key, tag) not in times:
            try:
                times[key, tag] = tag_time(get, PACKAGE_REPOS[key], tag)
            except FetchError as error:
                times[key, tag] = error
        if isinstance(times[key, tag], FetchError):
            raise times[key, tag]
        return times[key, tag]

    def is_new(expectation):
        young = young_tag(expectation.tags, released, now, upload_grace)
        if young is None:
            return None
        key, tag = young
        return f"{PACKAGE_REPOS[key]} tagged {tag} under {upload_grace.total_seconds() / 3600:g} hours ago"

    expectations, more = build_expectations(
        packages, release_sums, pins, require_release_from, tag_time=released, now=now, grace=release_grace,
    )
    findings += more
    slot = rotation_slot(now, slots)
    selected = select_files(expectations, newest, slot, slots, check_all)
    notes.append(f"rotation slot {slot} of {slots}; {len(expectations)} files known, {len(selected)} checked")
    if simulate_mismatch and selected:
        expectations[selected[0]].hashes = {"simulated": "0" * 64}
    for name in selected:
        findings += check_served(expectations[name], fetch, is_new)

    outputs = summarize(findings, simulated=simulate_mismatch)
    failed = outputs["failure_count"] != "0" or outputs["error_count"] != "0"
    return CheckResult(1 if failed else 0, outputs, findings, selected, notes)


def write_outputs(path, outputs):
    with open(path, "a") as handle:
        for key, value in outputs.items():
            handle.write(f"{key}={value.replace(chr(10), ' ')}\n")


def _markdown(result):
    lines = ["## iOS agent CDN integrity", ""]
    reported = [f for f in result.findings if f.kind != "pending"]
    lines.append(f"Checked {len(result.checked)} files on the CDN and the S3 origin. "
                 + ("No problems found." if not reported else f"{len(reported)} findings."))
    if result.findings:
        lines += ["", "| Result | File | Where | Detail |", "| --- | --- | --- | --- |"]
        lines += [f"| {f.kind} | {f.file} | {f.where} | {f.detail} |" for f in result.findings[:50]]
    lines += [""] + [f"- {note}" for note in result.notes]
    return "\n".join(lines) + "\n"


def _read_pins(path):
    with open(path) as handle:
        return parse_sha256sums(handle.read())


def _command_check(args):
    get = make_get(os.environ.get("GITHUB_TOKEN"))
    result = run_check(
        get, fetch_sha256,
        pins={key: _read_pins(os.path.join(args.pins, name)) for key, name in PIN_FILES.items()},
        now=datetime.now(timezone.utc),
        newest=args.newest, slots=args.slots, check_all=args.check_all,
        simulate_mismatch=args.simulate_mismatch,
        require_release_from=parse_version(args.require_release_checksums_from),
    )
    for finding in result.findings:
        print(f"{finding.kind}: {finding.file} ({finding.where}): {finding.detail}")
    for note in result.notes:
        print(note)
    print("checked:", ", ".join(result.checked) or "nothing")
    if os.environ.get("GITHUB_OUTPUT"):
        write_outputs(os.environ["GITHUB_OUTPUT"], result.outputs)
    if os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as handle:
            handle.write(_markdown(result))
    return result.exit_code


def _command_events(args):
    server, repository, run_id = (os.environ[k] for k in ("GITHUB_SERVER_URL", "GITHUB_REPOSITORY", "GITHUB_RUN_ID"))
    run = {"runUrl": f"{server}/{repository}/actions/runs/{run_id}", "runId": run_id, "repository": repository}
    print(json.dumps(build_events(args.monitor_result, json.loads(args.outputs_json or "{}"), run)))
    return 0


def _command_pin(args):
    """Writes the pinned hash files. Every file must be served identically by the CDN and S3 and,
    for packaged releases, match the tag's checksum. Run once; the outputs are reviewed and committed."""
    get = make_get(os.environ.get("GITHUB_TOKEN"))
    served = {}  # path -> [CDN result, S3 result], each a sha256 or a FetchError

    def serve(path):
        if path not in served:
            served[path] = []
            for root in (CDN_ROOT, S3_ROOT):
                try:
                    served[path].append(fetch_sha256(root + path))
                except FetchError as error:
                    served[path].append(error)
        return served[path]

    pins = {}
    for key, repo in PACKAGE_REPOS.items():
        packages, without_manifest = load_packages(get, repo)
        pins[key] = {}
        for tag, (url, checksum) in sorted(packages.items(), key=lambda item: parse_version(item[0])):
            path = path_from_url(url)
            if path is None:
                raise SystemExit(f"{repo} {tag} points at {url}, outside the download folders")
            if serve(path) != [checksum, checksum]:
                raise SystemExit(f"{repo} {tag}: {path} is served as {serve(path)}, Package.swift says {checksum}")
            pins[key][path] = checksum
            print(f"{repo} {tag}: {path} ok", file=sys.stderr)
        print(f"{repo} tags without a manifest: {', '.join(without_manifest) or 'none'}", file=sys.stderr)

    pins["legacy"] = {}
    for path in load_legacy_files(get, packaged=set().union(*pins.values())):
        cdn, s3 = serve(path)
        if all(isinstance(s, FetchError) and s.status == 404 for s in (cdn, s3)):
            print(f"legacy {path}: not served, skipped", file=sys.stderr)
            continue
        if isinstance(cdn, FetchError) or cdn != s3:
            raise SystemExit(f"legacy {path}: CDN and S3 do not serve the same file: {[cdn, s3]}")
        pins["legacy"][path] = cdn
        print(f"legacy {path}: ok", file=sys.stderr)

    for key, file_name in PIN_FILES.items():
        with open(os.path.join(args.pins, file_name), "w") as handle:
            handle.write(format_sha256sums(pins[key]))
    print("pinned " + ", ".join(f"{len(pins[key])} {key}" for key in PIN_FILES) + " files", file=sys.stderr)
    return 0


def main(argv=None):
    default_pins = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "integrity")
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    commands = parser.add_subparsers(dest="command", required=True)

    check = commands.add_parser("check", help="hash served files and compare them with the published hashes")
    check.add_argument("--newest", type=int, default=5, help="newest releases checked on every run")
    check.add_argument("--slots", type=int, default=48, help="runs per rotation through the older files")
    check.add_argument("--all", dest="check_all", action="store_true", help="check every file")
    check.add_argument("--simulate-mismatch", action="store_true", help="make the newest file fail, to test alerts")
    check.add_argument("--require-release-checksums-from", default="7.8.0",
                       help="first release that must attach SHA256SUMS to its GitHub Release")
    check.add_argument("--pins", default=default_pins)
    check.set_defaults(handler=_command_check)

    events = commands.add_parser("events", help="print the New Relic events for a finished monitor job")
    events.add_argument("--monitor-result", required=True)
    events.add_argument("--outputs-json", default="{}")
    events.set_defaults(handler=_command_events)

    pin = commands.add_parser("pin", help="write the pinned hash files (run once, then review and commit)")
    pin.add_argument("--pins", default=default_pins)
    pin.set_defaults(handler=_command_pin)

    args = parser.parse_args(argv)
    return args.handler(args)


if __name__ == "__main__":
    sys.exit(main())
