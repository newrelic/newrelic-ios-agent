import json
import os
import sys
import tempfile
import unittest
from datetime import datetime, timezone
from unittest import mock

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import ios_ipsw_monitor as mon  # noqa: E402

NOW = datetime(2026, 12, 8, 12, 0, tzinfo=timezone.utc)


def fw(identifier, version, build, released, uploaded=None):
    return {"identifier": identifier, "version": version, "buildid": build, "releasedate": released,
            "uploaddate": uploaded, "url": "https://updates.cdn-apple.com/%s_%s_%s_Restore.ipsw" % (identifier, version, build)}


FIRMWARES = [
    fw("iPhone17,2", "27.2.1", "24B156", "2026-12-01T18:00:00Z"),
    fw("iPhone14,5", "27.2.1", "24B156", "2026-11-30T18:00:00Z"),
    fw("iPad16,3", "27.2.1", "24B156", "2026-12-01T18:00:00Z"),
    fw("iPhone19,4", "27.1", "24A94425", "2026-12-05T18:00:00Z"),
    fw("iPhone17,2", "27.3", "24C5058a", "2026-12-06T18:00:00Z"),       # beta
    fw("iPhone10,3", "16.7.20", "20H400", None, "2026-12-07T10:00:00Z"),  # only an upload date
    fw("iPhone17,2", "27.0", "24A437", "2026-09-14T18:00:00Z"),          # outside the window
    fw("iPhone12,1", "26.9", "23J10", None, None),                       # no date at all
]


class CollectTests(unittest.TestCase):
    def test_ga_builds_end_in_a_digit(self):
        self.assertTrue(mon.is_ga("24A94425"))
        self.assertFalse(mon.is_ga("24C5058a"))
        self.assertFalse(mon.is_ga(""))

    def test_groups_by_build_and_skips_betas_and_undated(self):
        releases = mon.collect_releases(FIRMWARES)
        self.assertEqual(set(releases), {"24B156", "24A94425", "20H400", "24A437"})
        self.assertEqual(set(releases["24B156"].devices), {"iPhone17,2", "iPhone14,5", "iPad16,3"})

    def test_release_date_is_the_earliest_device_date(self):
        releases = mon.collect_releases(FIRMWARES)
        self.assertEqual(releases["24B156"].released, datetime(2026, 11, 30, 18, 0, tzinfo=timezone.utc))

    def test_upload_date_is_used_when_release_date_is_missing(self):
        releases = mon.collect_releases(FIRMWARES)
        self.assertEqual(releases["20H400"].released, datetime(2026, 12, 7, 10, 0, tzinfo=timezone.utc))

    def test_preferred_device_is_the_newest_iphone(self):
        release = mon.collect_releases(FIRMWARES)["24B156"]
        self.assertEqual(release.preferred_device(), "iPhone17,2")
        ipad_only = mon.Release("27.2", "24B1", NOW, {"iPad13,1": "u1", "iPad16,3": "u2"})
        self.assertEqual(ipad_only.preferred_device(), "iPad16,3")


class SelectTests(unittest.TestCase):
    def setUp(self):
        self.releases = mon.collect_releases(FIRMWARES)

    def test_new_is_in_the_window_and_not_seen_newest_first(self):
        new = mon.select_new(self.releases, ["24A94425"], NOW, 14)
        self.assertEqual([r.build for r in new], ["20H400", "24B156"])

    def test_seen_state_holds_only_builds_inside_the_window(self):
        self.assertEqual(mon.next_seen(self.releases, NOW, 14), ["20H400", "24A94425", "24B156"])

    def test_nothing_is_new_after_the_state_is_saved(self):
        seen = mon.next_seen(self.releases, NOW, 14)
        self.assertEqual(mon.select_new(self.releases, seen, NOW, 14), [])


class OutputTests(unittest.TestCase):
    def test_summary_and_slack_payload_list_each_new_build(self):
        new = mon.select_new(mon.collect_releases(FIRMWARES), [], NOW, 14)
        summary = mon.summary_markdown(new, 14)
        self.assertIn("| 27.2.1 | 24B156 | 2026-11-30 | iPad16,3, iPhone14,5, iPhone17,2 |", summary)
        self.assertIn("| 27.1 | 24A94425 | 2026-12-05 | iPhone19,4 |", summary)
        payload = mon.slack_payload(new, "https://example.invalid/run")
        self.assertIn("27.1 (24A94425)", payload["text"])
        self.assertIn("iPhone17,2_27.2.1_24B156_Restore.ipsw|iPhone17,2 IPSW>", payload["blocks"][1]["text"]["text"])

    def test_summary_when_nothing_is_new(self):
        self.assertIn("No new", mon.summary_markdown([], 14))


class MainTests(unittest.TestCase):
    def test_first_run_reports_then_second_run_is_quiet(self):
        with tempfile.TemporaryDirectory() as tmp:
            seen = os.path.join(tmp, "state", "seen.json")
            payload = os.path.join(tmp, "slack.json")
            output = os.path.join(tmp, "github_output")
            with mock.patch.object(mon, "fetch_firmwares", return_value=FIRMWARES), \
                    mock.patch.object(mon, "datetime", wraps=datetime) as fake_dt, \
                    mock.patch.dict(os.environ, {"GITHUB_OUTPUT": output}), \
                    mock.patch("sys.stdout"):
                fake_dt.now.return_value = NOW
                fake_dt.strptime = datetime.strptime
                mon.main(["--seen", seen, "--slack-payload", payload])
                self.assertTrue(os.path.exists(payload))
                os.remove(payload)
                mon.main(["--seen", seen, "--slack-payload", payload])
            self.assertFalse(os.path.exists(payload))
            with open(output) as f:
                self.assertEqual(f.read(), "new_count=3\nnew_count=0\n")
            with open(seen) as f:
                self.assertEqual(json.load(f), ["20H400", "24A94425", "24B156"])


if __name__ == "__main__":
    unittest.main()
