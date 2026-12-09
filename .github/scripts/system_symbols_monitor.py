#!/usr/bin/env python3
"""Reports iOS/iPadOS, tvOS and watchOS release builds that need their system symbols extracted.

Reads every build from AppleDB (api.appledb.dev), keeps device release builds published in the last
--days days, and drops builds listed in the --seen state file. Writes the remaining builds as a
Markdown summary and a Slack payload, and the updated state file. Uses only the Python standard library.
"""

import argparse
import json
import os
import re
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from datetime import date, datetime, timedelta, timezone

API = "https://api.appledb.dev/ios"
# The OS files to read. The iOS file also holds iPadOS.
OS_TYPES = ("iOS", "tvOS", "watchOS")
# AppleDB osStr -> the platform whose DeviceSupport folder and already_processed list the build belongs to.
PLATFORMS = {"iOS": "iOS", "iPadOS": "iOS", "tvOS": "tvOS", "watchOS": "watchOS"}
USER_AGENT = "newrelic-ios-agent-system-symbols-monitor"
_IDENTIFIER = re.compile(r"^([A-Za-z]+)(\d+),(\d+)$")


@dataclass
class Release:
    platform: str
    version: str
    build: str
    released: date
    devices: set = field(default_factory=set)
    # device identifier -> restore IPSW URL
    ipsws: dict = field(default_factory=dict)
    # Only ever preinstalled at the factory: no IPSW or OTA, so only a device sync has its symbols.
    factory_only: bool = False

    def preferred_ipsw(self):
        """(device, URL) of the IPSW to extract: the newest iPhone's, else the newest device's."""
        if not self.ipsws:
            return None
        device = max(self.ipsws, key=device_rank)
        return device, self.ipsws[device]

    def newest_device(self):
        return max(self.devices, key=device_rank)


def device_rank(identifier):
    match = _IDENTIFIER.match(identifier)
    if not match:
        return (0, 0, 0)
    family, major, minor = match.groups()
    return (1 if family == "iPhone" else 0, int(major), int(minor))


def is_device_release(entry):
    """A shipped device build: not a beta, RC, internal build, simulator runtime or SDK, and dated."""
    build = entry.get("build") or ""
    version = entry.get("version") or ""
    return (entry.get("osStr") in PLATFORMS
            and not entry.get("beta") and not entry.get("rc") and not entry.get("internal")
            and build[-1:].isdigit()
            and "Simulator" not in version and "SDK" not in version
            and parse_date(entry.get("released")) is not None)


def parse_date(value):
    try:
        return datetime.strptime(value or "", "%Y-%m-%d").date()
    except ValueError:
        return None


def collect_releases(entries):
    """Groups AppleDB entries by build: an iOS and an iPadOS entry for the same build become one release."""
    releases = {}
    for entry in entries:
        if not is_device_release(entry):
            continue
        released = parse_date(entry["released"])
        factory_only = bool(entry.get("preinstalled")) and not entry.get("signed")
        release = releases.get(entry["build"])
        if release is None:
            release = releases[entry["build"]] = Release(
                PLATFORMS[entry["osStr"]], entry["version"], entry["build"], released, factory_only=factory_only)
        release.released = min(release.released, released)
        release.factory_only = release.factory_only and factory_only
        release.devices.update(d for d in entry.get("deviceMap") or [] if _IDENTIFIER.match(d))
        for source in entry.get("sources") or []:
            links = [link["url"] for link in source.get("links") or [] if link.get("url", "").startswith("https://")]
            if source.get("type") == "ipsw" and links:
                for device in source.get("deviceMap") or []:
                    release.ipsws.setdefault(device, links[0])
    return {build: r for build, r in releases.items() if r.devices}


def select_new(releases, seen, today, days):
    """Builds released within `days` of `today` that are not in `seen`, newest first."""
    cutoff = today - timedelta(days=days)
    new = [r for r in releases.values() if r.released >= cutoff and r.build not in seen]
    return sorted(new, key=lambda r: (r.released, r.platform, r.build), reverse=True)


def next_seen(releases, today, days):
    """State to save: every build inside the window has now been reported. Builds that age out of
    the window are dropped, since select_new never returns them."""
    cutoff = today - timedelta(days=days)
    return sorted(r.build for r in releases.values() if r.released >= cutoff)


def device_list(release):
    ids = sorted(release.devices, key=device_rank)
    return ", ".join(ids) if len(ids) <= 3 else "%d devices" % len(ids)


def how_to_get(release):
    """(Markdown, Slack mrkdwn) for where the symbols come from."""
    ipsw = release.preferred_ipsw()
    if ipsw:
        device, url = ipsw
        return "[%s IPSW](%s)" % (device, url), "<%s|%s IPSW>" % (url, device)
    if release.factory_only:
        text = "factory-installed only: sync a device"
        return text, text
    command = "ipsw download ota --platform %s --device %s --build %s" % (
        release.platform.lower(), release.newest_device(), release.build)
    return "OTA: `%s`" % command, "OTA: `%s`" % command


def summary_markdown(new, days):
    if not new:
        return "No new iOS, tvOS or watchOS release builds in the last %d days.\n" % days
    lines = ["New release builds to extract system symbols for:", "",
             "| Platform | Version | Build | Released | Devices | Symbols from |", "|---|---|---|---|---|---|"]
    for r in new:
        lines.append("| %s | %s | %s | %s | %s | %s |" % (
            r.platform, r.version, r.build, r.released.isoformat(), device_list(r), how_to_get(r)[0]))
    return "\n".join(lines) + "\n"


def slack_payload(new, run_url):
    items = ["*%s %s* (%s), released %s, %s\n%s" % (
        r.platform, r.version, r.build, r.released.isoformat(), device_list(r), how_to_get(r)[1]) for r in new]
    return {
        "text": "New release builds to extract system symbols for: "
                + ", ".join("%s %s (%s)" % (r.platform, r.version, r.build) for r in new),
        "blocks": [
            {"type": "header", "text": {"type": "plain_text", "text": ":apple: New Apple releases need system symbols"}},
            {"type": "section", "text": {"type": "mrkdwn", "text": "\n\n".join(items)}},
            {"type": "context", "elements": [{"type": "mrkdwn", "text":
                "Steps in `ipsw/README.md` in ios-system-symbols. <%s|Run>" % run_url}]},
        ],
    }


def get_json(url, attempts=3):
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Accept": "application/json"})
    for attempt in range(1, attempts + 1):
        try:
            with urllib.request.urlopen(request, timeout=120) as response:
                return json.load(response)
        except (urllib.error.URLError, TimeoutError, json.JSONDecodeError):
            if attempt == attempts:
                raise
            time.sleep(5 * attempt)


def fetch_entries():
    entries = []
    for os_type in OS_TYPES:
        entries.extend(get_json("%s/%s/main.json" % (API, os_type)))
    print("Read %d AppleDB entries" % len(entries), file=sys.stderr)
    return entries


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seen", required=True, help="JSON list of builds already reported; created if missing")
    parser.add_argument("--days", type=int, default=30, help="only builds released in this many days")
    parser.add_argument("--summary", help="append the Markdown summary to this file")
    parser.add_argument("--slack-payload", help="write the Slack payload here when there are new builds")
    args = parser.parse_args(argv)

    seen = []
    if os.path.exists(args.seen):
        with open(args.seen) as f:
            seen = json.load(f)

    today = datetime.now(timezone.utc).date()
    releases = collect_releases(fetch_entries())
    new = select_new(releases, seen, today, args.days)

    summary = summary_markdown(new, args.days)
    print(summary)
    if args.summary:
        with open(args.summary, "a") as f:
            f.write(summary)
    if new and args.slack_payload:
        os.makedirs(os.path.dirname(os.path.abspath(args.slack_payload)), exist_ok=True)
        run_url = "%s/%s/actions/runs/%s" % (os.environ.get("GITHUB_SERVER_URL", "https://github.com"),
                                             os.environ.get("GITHUB_REPOSITORY", ""), os.environ.get("GITHUB_RUN_ID", ""))
        with open(args.slack_payload, "w") as f:
            json.dump(slack_payload(new, run_url), f)

    os.makedirs(os.path.dirname(os.path.abspath(args.seen)), exist_ok=True)
    with open(args.seen, "w") as f:
        json.dump(next_seen(releases, today, args.days), f)

    if "GITHUB_OUTPUT" in os.environ:
        with open(os.environ["GITHUB_OUTPUT"], "a") as f:
            f.write("new_count=%d\n" % len(new))
    return 0


if __name__ == "__main__":
    sys.exit(main())
