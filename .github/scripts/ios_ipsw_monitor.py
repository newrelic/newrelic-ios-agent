#!/usr/bin/env python3
"""Reports iOS/iPadOS release (GA) builds that need their system symbols extracted.

Scans every iPhone and iPad on api.ipsw.me, keeps release builds published in the last --days days,
and drops builds listed in the --seen state file. Writes the remaining builds as a Markdown summary
and a Slack payload, and the updated state file. Uses only the Python standard library.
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
from datetime import datetime, timedelta, timezone

API = "https://api.ipsw.me/v4"
USER_AGENT = "newrelic-ios-agent-ipsw-monitor"
FAMILIES = ("iPhone", "iPad")
_IDENTIFIER = re.compile(r"^([A-Za-z]+)(\d+),(\d+)$")


@dataclass
class Release:
    version: str
    build: str
    released: datetime
    # identifier -> IPSW URL
    devices: dict = field(default_factory=dict)

    def preferred_device(self):
        """The newest iPhone, else the newest device: the IPSW to extract."""
        def rank(identifier):
            match = _IDENTIFIER.match(identifier)
            if not match:
                return (0, 0, 0)
            family, major, minor = match.groups()
            return (1 if family == "iPhone" else 0, int(major), int(minor))
        return max(self.devices, key=rank)


def is_ga(build):
    """Release builds end in a digit; betas end in a letter (24A5390f)."""
    return bool(build) and build[-1].isdigit()


def parse_date(value):
    if not value:
        return None
    return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc)


def collect_releases(firmwares):
    """Groups ipsw.me firmware entries by build. Skips betas and entries without a date."""
    releases = {}
    for fw in firmwares:
        build = fw.get("buildid", "")
        released = parse_date(fw.get("releasedate")) or parse_date(fw.get("uploaddate"))
        if not is_ga(build) or released is None:
            continue
        release = releases.setdefault(build, Release(fw["version"], build, released))
        release.released = min(release.released, released)
        release.devices[fw["identifier"]] = fw["url"]
    return releases


def select_new(releases, seen, now, days):
    """Builds released within `days` of `now` that are not in `seen`, newest first."""
    cutoff = now - timedelta(days=days)
    new = [r for r in releases.values() if r.released >= cutoff and r.build not in seen]
    return sorted(new, key=lambda r: r.released, reverse=True)


def next_seen(releases, now, days):
    """State to save: every build inside the window has now been reported. Builds that age out of
    the window are dropped, since select_new never returns them."""
    cutoff = now - timedelta(days=days)
    return sorted(r.build for r in releases.values() if r.released >= cutoff)


def device_list(release):
    ids = sorted(release.devices)
    return ", ".join(ids) if len(ids) <= 3 else "%d devices" % len(ids)


def summary_markdown(new, days):
    if not new:
        return "No new iOS/iPadOS release builds in the last %d days.\n" % days
    lines = ["New iOS/iPadOS release builds to extract symbols for:", "",
             "| Version | Build | Released | Devices | IPSW |", "|---|---|---|---|---|"]
    for r in new:
        device = r.preferred_device()
        lines.append("| %s | %s | %s | %s | [%s](%s) |" % (
            r.version, r.build, r.released.date().isoformat(), device_list(r), device, r.devices[device]))
    return "\n".join(lines) + "\n"


def slack_payload(new, run_url):
    items = []
    for r in new:
        device = r.preferred_device()
        items.append("*%s* (%s), released %s, %s\n<%s|%s IPSW>" % (
            r.version, r.build, r.released.date().isoformat(), device_list(r), r.devices[device], device))
    return {
        "text": "New iOS release builds to extract symbols for: "
                + ", ".join("%s (%s)" % (r.version, r.build) for r in new),
        "blocks": [
            {"type": "header", "text": {"type": "plain_text", "text": ":apple: New iOS releases need system symbols"}},
            {"type": "section", "text": {"type": "mrkdwn", "text": "\n\n".join(items)}},
            {"type": "context", "elements": [{"type": "mrkdwn", "text":
                "Extract with `ipsw/ipsw_to_devicesupport.sh <IPSW URL>` in ios-system-symbols. <%s|Run>" % run_url}]},
        ],
    }


def get_json(url, attempts=3):
    request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT, "Accept": "application/json"})
    for attempt in range(1, attempts + 1):
        try:
            with urllib.request.urlopen(request, timeout=30) as response:
                return json.load(response)
        except (urllib.error.URLError, TimeoutError, json.JSONDecodeError):
            if attempt == attempts:
                raise
            time.sleep(2 * attempt)


def fetch_firmwares():
    devices = [d["identifier"] for d in get_json(API + "/devices")
               if d["identifier"].startswith(FAMILIES)]
    firmwares = []
    for identifier in devices:
        data = get_json("%s/device/%s?type=ipsw" % (API, identifier))
        for fw in data.get("firmwares", []):
            fw.setdefault("identifier", identifier)
            firmwares.append(fw)
    print("Scanned %d devices, %d firmware entries" % (len(devices), len(firmwares)), file=sys.stderr)
    return firmwares


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--seen", required=True, help="JSON list of builds already reported; created if missing")
    parser.add_argument("--days", type=int, default=14, help="only builds released in this many days")
    parser.add_argument("--summary", help="append the Markdown summary to this file")
    parser.add_argument("--slack-payload", help="write the Slack payload here when there are new builds")
    args = parser.parse_args(argv)

    seen = []
    if os.path.exists(args.seen):
        with open(args.seen) as f:
            seen = json.load(f)

    now = datetime.now(timezone.utc)
    releases = collect_releases(fetch_firmwares())
    new = select_new(releases, seen, now, args.days)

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
        json.dump(next_seen(releases, now, args.days), f)

    if "GITHUB_OUTPUT" in os.environ:
        with open(os.environ["GITHUB_OUTPUT"], "a") as f:
            f.write("new_count=%d\n" % len(new))
    return 0


if __name__ == "__main__":
    sys.exit(main())
