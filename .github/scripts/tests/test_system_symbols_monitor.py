import json
import os
import sys
import tempfile
import unittest
from datetime import date, datetime, timezone
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import system_symbols_monitor as mon  # noqa: E402

TODAY = date(2026, 12, 8)


def ipsw(device, version, build):
    return {"type": "ipsw", "deviceMap": [device], "links": [
        {"url": "https://updates.cdn-apple.com/%s_%s_%s_Restore.ipsw" % (device, version, build)},
        {"url": "http://updates-http.cdn-apple.com/%s_%s_%s_Restore.ipsw" % (device, version, build)}]}


def entry(os_str, version, build, released, devices, sources=(), **extra):
    e = {"osStr": os_str, "version": version, "build": build, "uniqueBuild": build, "released": released,
         "deviceMap": list(devices), "sources": list(sources), "beta": False, "rc": False,
         "preinstalled": [], "signed": list(devices)}
    e.update(extra)
    return e


ENTRIES = [
    entry("iOS", "27.2.1", "24B156", "2026-11-09", ["iPhone17,2", "iPhone14,5"],
          [ipsw("iPhone14,5", "27.2.1", "24B156"), ipsw("iPhone17,2", "27.2.1", "24B156")]),
    entry("iPadOS", "27.2.1", "24B156", "2026-11-08", ["iPad16,3"], [ipsw("iPad16,3", "27.2.1", "24B156")]),
    entry("tvOS", "27.2.1", "24K157", "2026-11-13", ["AppleTV11,1", "AppleTV14,1", "AppleTV14,1-wifi"]),
    entry("watchOS", "27.2.1", "24S132", "2026-11-09", ["Watch7,1", "Watch8,5"],
          [ipsw("Watch7,1", "27.2.1", "24S132"), ipsw("Watch8,5", "27.2.1", "24S132")]),
    entry("tvOS", "27.0", "24J8363", "2026-11-13", ["AppleTV18,1"], preinstalled=["AppleTV18,1"], signed=[]),
    entry("iOS", "27.3 beta 3", "24C5058a", "2026-11-30", ["iPhone17,2"], beta=True),
    entry("iOS", "27.3 RC", "24C65", "2026-12-07", ["iPhone17,2"], rc=True),
    entry("tvOS", "27.2 Simulator", "24K150", "2026-10-29", ["tvOS Simulator"], uniqueBuild="24K150-sim"),
    entry("watchOS", "27.2 SDK", "24S118", "2026-10-29", ["watchOS SDK"], uniqueBuild="24S118-27B52-SDK"),
    entry("iOS", "26.9", "23J10", "", ["iPhone12,1"]),                     # no release date
    entry("macOS", "27.2.1", "26B131", "2026-11-09", ["Mac16,1"]),          # not a platform we symbolicate
    entry("iOS", "27.0", "24A437", "2026-09-14", ["iPhone17,2"]),           # outside a 30-day window
]


class CollectTests(unittest.TestCase):
    def setUp(self):
        self.releases = mon.collect_releases(ENTRIES)

    def test_keeps_dated_device_release_builds_only(self):
        self.assertEqual(set(self.releases), {"24B156", "24K157", "24S132", "24J8363", "24A437"})

    def test_ios_and_ipados_entries_of_a_build_merge(self):
        release = self.releases["24B156"]
        self.assertEqual(release.platform, "iOS")
        self.assertEqual(release.devices, {"iPhone17,2", "iPhone14,5", "iPad16,3"})
        self.assertEqual(release.released, date(2026, 11, 8))

    def test_platform_follows_the_os(self):
        self.assertEqual(self.releases["24K157"].platform, "tvOS")
        self.assertEqual(self.releases["24S132"].platform, "watchOS")

    def test_model_suffixes_are_not_devices(self):
        self.assertEqual(self.releases["24K157"].devices, {"AppleTV11,1", "AppleTV14,1"})

    def test_preferred_ipsw_is_the_newest_iphone_over_https(self):
        device, url = self.releases["24B156"].preferred_ipsw()
        self.assertEqual(device, "iPhone17,2")
        self.assertTrue(url.startswith("https://"))
        self.assertEqual(self.releases["24S132"].preferred_ipsw()[0], "Watch8,5")
        self.assertIsNone(self.releases["24K157"].preferred_ipsw())

    def test_factory_only_builds_are_flagged(self):
        self.assertTrue(self.releases["24J8363"].factory_only)
        self.assertFalse(self.releases["24K157"].factory_only)


class SelectTests(unittest.TestCase):
    def setUp(self):
        self.releases = mon.collect_releases(ENTRIES)

    def test_new_is_in_the_window_and_not_seen_newest_first(self):
        new = mon.select_new(self.releases, ["24J8363"], TODAY, 30)
        self.assertEqual([r.build for r in new], ["24K157", "24S132", "24B156"])

    def test_seen_state_holds_only_builds_inside_the_window(self):
        self.assertEqual(mon.next_seen(self.releases, TODAY, 30), ["24B156", "24J8363", "24K157", "24S132"])

    def test_nothing_is_new_after_the_state_is_saved(self):
        seen = mon.next_seen(self.releases, TODAY, 30)
        self.assertEqual(mon.select_new(self.releases, seen, TODAY, 30), [])


class OutputTests(unittest.TestCase):
    def setUp(self):
        self.new = mon.select_new(mon.collect_releases(ENTRIES), [], TODAY, 30)

    def test_summary_lists_each_build_with_its_symbol_source(self):
        summary = mon.summary_markdown(self.new, 30)
        self.assertIn("| iOS | 27.2.1 | 24B156 | 2026-11-08 | iPad16,3, iPhone14,5, iPhone17,2 | [iPhone17,2 IPSW](https://", summary)
        self.assertIn("| watchOS | 27.2.1 | 24S132 | 2026-11-09 | Watch7,1, Watch8,5 | [Watch8,5 IPSW](https://", summary)
        self.assertIn("| tvOS | 27.2.1 | 24K157 | 2026-11-13 | AppleTV11,1, AppleTV14,1 | "
                      "OTA: run System Symbols OTA Extract with device `AppleTV14,1`, build `24K157` |", summary)
        self.assertIn("| tvOS | 27.0 | 24J8363 | 2026-11-13 | AppleTV18,1 | factory-installed only: sync a device |", summary)

    def test_slack_payload_lists_each_build(self):
        payload = mon.slack_payload(self.new, "https://example.invalid/run")
        self.assertIn("tvOS 27.2.1 (24K157)", payload["text"])
        self.assertIn("watchOS 27.2.1 (24S132)", payload["text"])
        self.assertIn("iPhone17,2_27.2.1_24B156_Restore.ipsw|iPhone17,2 IPSW>", payload["blocks"][1]["text"]["text"])

    def test_summary_when_nothing_is_new(self):
        self.assertIn("No new", mon.summary_markdown([], 30))


class MainTests(unittest.TestCase):
    def test_first_run_reports_then_second_run_is_quiet(self):
        with tempfile.TemporaryDirectory() as tmp:
            seen = os.path.join(tmp, "state", "seen.json")
            payload = os.path.join(tmp, "slack.json")
            output = os.path.join(tmp, "github_output")
            with mock.patch.object(mon, "fetch_entries", return_value=ENTRIES), \
                    mock.patch.object(mon, "datetime", wraps=datetime) as fake_dt, \
                    mock.patch.dict(os.environ, {"GITHUB_OUTPUT": output}), \
                    mock.patch("sys.stdout"):
                fake_dt.now.return_value = datetime(2026, 12, 8, 20, 17, tzinfo=timezone.utc)
                fake_dt.strptime = datetime.strptime
                mon.main(["--seen", seen, "--slack-payload", payload])
                self.assertTrue(os.path.exists(payload))
                os.remove(payload)
                mon.main(["--seen", seen, "--slack-payload", payload])
            self.assertFalse(os.path.exists(payload))
            with open(output) as f:
                self.assertEqual(f.read(), "new_count=4\nnew_count=0\n")
            with open(seen) as f:
                self.assertEqual(json.load(f), ["24B156", "24J8363", "24K157", "24S132"])


if __name__ == "__main__":
    unittest.main()
