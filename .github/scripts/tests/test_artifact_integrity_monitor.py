import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), ".."))

import artifact_integrity_monitor as aim  # noqa: E402

HASH_A = "a" * 64
HASH_B = "b" * 64

PACKAGE_SWIFT_7_7_11 = """// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "NewRelic",
    platforms: [
        .iOS(.v15), .macOS(.v10_14), .tvOS(.v15), .watchOS(.v10)
    ],
    products: [
        .library(
            name: "NewRelic",
            targets: ["NewRelicPackage", "NewRelic"]),
    ],
    targets: [
        .target(
            name: "NewRelicPackage",
            dependencies: []),
        .binaryTarget(name: "NewRelic",
                      url: "https://download.newrelic.com/ios_agent/NewRelic_XCFramework_Agent_7.7.11.zip",
                      checksum: "00fac381ff7a9bca2ebb922fc39bd05a6a90dddb1dd4863ceaa63cbbf4ff7e1e")
    ]
)
"""


class ParseVersionTests(unittest.TestCase):
    def test_release_tags(self):
        cases = {
            "7.7.11": (7, 7, 11),
            "3.412": (3, 412),
            "4.186.1": (4, 186, 1),
        }
        for text, want in cases.items():
            with self.subTest(text=text):
                self.assertEqual(aim.parse_version(text), want)

    def test_non_release_tags_are_rejected(self):
        for text in ["7.7.11-rc.1", "v7.7.11", "7.7.11-dev.62", "latest", ""]:
            with self.subTest(text=text):
                self.assertIsNone(aim.parse_version(text))

    def test_version_from_file_name(self):
        cases = {
            "NewRelic_XCFramework_Agent_7.7.11.zip": (7, 7, 11),
            "NewRelic_iOS_Agent_4.186.1.zip": (4, 186, 1),
            "NewRelic_iOS_Agent_3.412.zip": (3, 412),
        }
        for name, want in cases.items():
            with self.subTest(name=name):
                self.assertEqual(aim.version_from_file_name(name), want)

    def test_file_name_without_a_version(self):
        self.assertIsNone(aim.version_from_file_name("NewRelic_XCFramework_Agent_latest.zip"))


class ParsePackageSwiftTests(unittest.TestCase):
    def test_reads_binary_target_url_and_checksum(self):
        self.assertEqual(
            aim.parse_package_swift(PACKAGE_SWIFT_7_7_11),
            (
                "https://download.newrelic.com/ios_agent/NewRelic_XCFramework_Agent_7.7.11.zip",
                "00fac381ff7a9bca2ebb922fc39bd05a6a90dddb1dd4863ceaa63cbbf4ff7e1e",
            ),
        )

    def test_manifest_without_binary_target(self):
        self.assertIsNone(aim.parse_package_swift('let package = Package(name: "NewRelic")'))

    def test_uppercase_checksum_is_normalized(self):
        text = PACKAGE_SWIFT_7_7_11.replace(
            "00fac381ff7a9bca2ebb922fc39bd05a6a90dddb1dd4863ceaa63cbbf4ff7e1e",
            "00FAC381FF7A9BCA2EBB922FC39BD05A6A90DDDB1DD4863CEAA63CBBF4FF7E1E",
        )
        self.assertEqual(
            aim.parse_package_swift(text)[1],
            "00fac381ff7a9bca2ebb922fc39bd05a6a90dddb1dd4863ceaa63cbbf4ff7e1e",
        )


class PathFromUrlTests(unittest.TestCase):
    def test_url_in_a_download_folder(self):
        cases = {
            "https://download.newrelic.com/ios_agent/NewRelic_iOS_Agent_6.14.0.zip":
                "ios_agent/NewRelic_iOS_Agent_6.14.0.zip",
            "https://download.newrelic.com/ios-v5/NewRelic_XCFramework_Agent_7.7.4-rc.2511.zip":
                "ios-v5/NewRelic_XCFramework_Agent_7.7.4-rc.2511.zip",
        }
        for url, want in cases.items():
            with self.subTest(url=url):
                self.assertEqual(aim.path_from_url(url), want)

    def test_urls_elsewhere_are_rejected(self):
        for url in [
            "https://download.newrelic.com/android_agent/NewRelic_XCFramework_Agent_7.7.11.zip",
            "https://download.newrelic.com/NewRelic_XCFramework_Agent_7.7.11.zip",
            "https://download.newrelic.com/ios_agent/",
            "https://example.com/ios_agent/NewRelic_XCFramework_Agent_7.7.11.zip",
            "http://download.newrelic.com/ios_agent/NewRelic_XCFramework_Agent_7.7.11.zip",
            "https://download.newrelic.com/ios_agent/nested/NewRelic_XCFramework_Agent_7.7.11.zip",
        ]:
            with self.subTest(url=url):
                self.assertIsNone(aim.path_from_url(url))


class ParseSha256SumsTests(unittest.TestCase):
    def test_text_and_binary_mode_lines(self):
        text = (
            f"{HASH_A}  NewRelic_XCFramework_Agent_7.8.0.zip\n"
            f"{HASH_B.upper()} *NewRelic_XCFramework_Agent_7.8.0.dSYMs.zip\n"
            "\n"
        )
        self.assertEqual(
            aim.parse_sha256sums(text),
            {
                "NewRelic_XCFramework_Agent_7.8.0.zip": HASH_A,
                "NewRelic_XCFramework_Agent_7.8.0.dSYMs.zip": HASH_B,
            },
        )

    def test_malformed_line_is_an_error(self):
        with self.assertRaises(ValueError):
            aim.parse_sha256sums(f"{HASH_A[:-1]}  NewRelic_XCFramework_Agent_7.8.0.zip\n")

    def test_same_file_listed_twice_with_different_hashes_is_an_error(self):
        with self.assertRaises(ValueError):
            aim.parse_sha256sums(f"{HASH_A}  a.zip\n{HASH_B}  a.zip\n")


from datetime import datetime, timedelta, timezone  # noqa: E402

NOW = datetime(2026, 12, 1, 12, 0, tzinfo=timezone.utc)
CDN = "https://download.newrelic.com/ios_agent/"
ZIP_7_7_11 = "NewRelic_XCFramework_Agent_7.7.11.zip"
ZIP_7_8_0 = "NewRelic_XCFramework_Agent_7.8.0.zip"
P_7_7_11 = "ios_agent/" + ZIP_7_7_11
P_7_8_0 = "ios_agent/" + ZIP_7_8_0
RC_7_7_4 = "ios-v5/NewRelic_XCFramework_Agent_7.7.4-rc.2511.zip"
STAGING = "https://download.newrelic.com/ios-v5/"


def tag_released(hours_ago):
    return lambda repo, tag: NOW - timedelta(hours=hours_ago)


def tag_lookup_fails(repo, tag):
    raise aim.FetchError("unavailable", "HTTP 502", status=502)


def build(spm=None, agent=None, release_sums=None, pins=None, tag_time=tag_released(48)):
    return aim.build_expectations(
        packages={"spm": spm or {}, "agent": agent or {}},
        release_sums=release_sums or {},
        pins=pins or {},
        require_release_from=(7, 8, 0),
        tag_time=tag_time,
        now=NOW,
        grace=timedelta(hours=3),
    )


def kinds(findings):
    return [(f.kind, f.file, f.where) for f in findings]


class BuildExpectationsTests(unittest.TestCase):
    def test_release_before_the_cutoff_needs_only_the_package_checksum(self):
        expectations, findings = build(spm={"7.7.11": (CDN + ZIP_7_7_11, HASH_A)})
        self.assertEqual(findings, [])
        self.assertEqual(expectations[P_7_7_11].hashes, {"spm 7.7.11": HASH_A})
        self.assertEqual(expectations[P_7_7_11].version, (7, 7, 11))

    def test_expectations_record_the_tags_that_point_at_them(self):
        expectations, _ = build(
            spm={"7.7.11": (CDN + ZIP_7_7_11, HASH_A)},
            agent={"7.7.11": (CDN + ZIP_7_7_11, HASH_A)},
        )
        self.assertEqual(expectations[P_7_7_11].tags, [("agent", "7.7.11"), ("spm", "7.7.11")])

    def test_both_repos_pointing_at_the_same_file_add_both_sources(self):
        expectations, findings = build(
            spm={"7.7.11": (CDN + ZIP_7_7_11, HASH_A)},
            agent={"7.7.11": (CDN + ZIP_7_7_11, HASH_A)},
        )
        self.assertEqual(findings, [])
        self.assertEqual(expectations[P_7_7_11].hashes, {"spm 7.7.11": HASH_A, "agent 7.7.11": HASH_A})

    def test_repos_with_different_checksums_for_the_same_file_are_a_mismatch(self):
        _, findings = build(
            spm={"7.7.11": (CDN + ZIP_7_7_11, HASH_A)},
            agent={"7.7.11": (CDN + ZIP_7_7_11, HASH_B)},
        )
        self.assertEqual(kinds(findings), [("mismatch", P_7_7_11, "sources")])

    def test_two_tags_of_one_repo_with_different_checksums_for_the_same_file_are_a_mismatch(self):
        rc = "NewRelic_XCFramework_Agent_7.4.1-rc.156.zip"
        _, findings = build(agent={"7.4.1": (STAGING + rc, HASH_A), "7.4.2": (STAGING + rc, HASH_B)})
        self.assertEqual(kinds(findings), [("mismatch", "ios-v5/" + rc, "sources")])

    def test_a_release_tag_pointing_at_the_staging_folder_is_expected_there(self):
        expectations, findings = build(agent={"7.7.4": (STAGING + RC_7_7_4.split("/")[1], HASH_A)})
        self.assertEqual(findings, [])
        self.assertEqual((expectations[RC_7_7_4].version, expectations[RC_7_7_4].hashes),
                         ((7, 7, 4), {"agent 7.7.4": HASH_A}))

    def test_pinned_copy_that_agrees_is_added_as_a_second_source(self):
        expectations, findings = build(
            spm={"7.7.11": (CDN + ZIP_7_7_11, HASH_A)},
            pins={"spm": {P_7_7_11: HASH_A}},
        )
        self.assertEqual(findings, [])
        self.assertEqual(expectations[P_7_7_11].hashes, {"spm 7.7.11": HASH_A, "pinned spm": HASH_A})

    def test_package_checksum_that_differs_from_the_pinned_copy_is_a_mismatch(self):
        _, findings = build(
            spm={"7.7.11": (CDN + ZIP_7_7_11, HASH_B)},
            pins={"spm": {P_7_7_11: HASH_A}},
        )
        self.assertEqual(kinds(findings), [("mismatch", P_7_7_11, "sources")])

    def test_pinned_file_that_no_tag_lists_any_more_is_missing(self):
        _, findings = build(pins={"spm": {P_7_7_11: HASH_A}})
        self.assertEqual(kinds(findings), [("missing", P_7_7_11, "spm")])

    def test_a_pinned_file_is_missing_from_the_repo_that_moved_its_tag_even_if_the_other_still_lists_it(self):
        _, findings = build(
            spm={"7.7.11": (CDN + "NewRelic_XCFramework_Agent_7.7.11-swapped.zip", HASH_B)},
            agent={"7.7.11": (CDN + ZIP_7_7_11, HASH_A)},
            pins={"spm": {P_7_7_11: HASH_A}, "agent": {P_7_7_11: HASH_A}},
        )
        self.assertEqual(kinds(findings), [("missing", P_7_7_11, "spm")])

    def test_package_url_outside_the_download_folders_is_a_mismatch(self):
        expectations, findings = build(
            spm={"7.7.11": ("https://example.com/ios_agent/" + ZIP_7_7_11, HASH_A)}
        )
        self.assertEqual(kinds(findings), [("mismatch", "7.7.11", "spm")])
        self.assertEqual(expectations, {})

    def test_release_from_the_cutoff_without_sha256sums_is_missing(self):
        _, findings = build(spm={"7.8.0": (CDN + ZIP_7_8_0, HASH_A)})
        self.assertEqual(kinds(findings), [("missing", P_7_8_0, "release")])

    def test_a_release_in_both_repos_without_sha256sums_is_reported_once(self):
        _, findings = build(
            spm={"7.8.0": (CDN + ZIP_7_8_0, HASH_A)},
            agent={"7.8.0": (CDN + ZIP_7_8_0, HASH_A)},
        )
        self.assertEqual(kinds(findings), [("missing", P_7_8_0, "release")])

    def test_new_release_without_sha256sums_yet_is_pending(self):
        _, findings = build(
            spm={"7.8.0": (CDN + ZIP_7_8_0, HASH_A)},
            tag_time=tag_released(1),
        )
        self.assertEqual(kinds(findings), [("pending", P_7_8_0, "release")])

    def test_release_is_pending_while_either_repo_tag_is_new(self):
        _, findings = build(
            spm={"7.8.0": (CDN + ZIP_7_8_0, HASH_A)},
            agent={"7.8.0": (CDN + ZIP_7_8_0, HASH_A)},
            tag_time=lambda repo, tag: NOW - timedelta(hours=1 if repo == "agent" else 48),
        )
        self.assertEqual(kinds(findings), [("pending", P_7_8_0, "release")])

    def test_release_without_sha256sums_whose_tag_cannot_be_dated_is_unavailable(self):
        _, findings = build(spm={"7.8.0": (CDN + ZIP_7_8_0, HASH_A)}, tag_time=tag_lookup_fails)
        self.assertEqual(kinds(findings), [("unavailable", P_7_8_0, "release")])

    def test_release_is_pending_while_one_tag_is_new_even_if_another_cannot_be_dated(self):
        def tag_time(repo, tag):
            return tag_lookup_fails(repo, tag) if repo == "agent" else NOW - timedelta(hours=1)
        _, findings = build(
            spm={"7.8.0": (CDN + ZIP_7_8_0, HASH_A)},
            agent={"7.8.0": (CDN + ZIP_7_8_0, HASH_A)},
            tag_time=tag_time,
        )
        self.assertEqual(kinds(findings), [("pending", P_7_8_0, "release")])

    def test_sha256sums_that_agrees_is_added_as_a_source(self):
        expectations, findings = build(
            spm={"7.8.0": (CDN + ZIP_7_8_0, HASH_A)},
            release_sums={"7.8.0": {ZIP_7_8_0: HASH_A}},
        )
        self.assertEqual(findings, [])
        self.assertEqual(expectations[P_7_8_0].hashes, {"spm 7.8.0": HASH_A, "release": HASH_A})

    def test_sha256sums_that_differs_from_the_package_checksum_is_a_mismatch(self):
        _, findings = build(
            spm={"7.8.0": (CDN + ZIP_7_8_0, HASH_A)},
            release_sums={"7.8.0": {ZIP_7_8_0: HASH_B}},
        )
        self.assertEqual(kinds(findings), [("mismatch", P_7_8_0, "sources")])

    def test_sha256sums_before_the_cutoff_is_still_compared(self):
        _, findings = build(
            spm={"7.7.12": (CDN + "NewRelic_XCFramework_Agent_7.7.12.zip", HASH_A)},
            release_sums={"7.7.12": {"NewRelic_XCFramework_Agent_7.7.12.zip": HASH_B}},
        )
        self.assertEqual(kinds(findings), [("mismatch", "ios_agent/NewRelic_XCFramework_Agent_7.7.12.zip", "sources")])

    def test_sha256sums_that_does_not_list_the_package_zip_is_missing(self):
        _, findings = build(
            spm={"7.8.0": (CDN + ZIP_7_8_0, HASH_A)},
            release_sums={"7.8.0": {"something_else.zip": HASH_B}},
        )
        self.assertEqual(kinds(findings), [("missing", P_7_8_0, "release")])

    def test_files_in_sha256sums_that_no_package_points_at_are_ignored(self):
        expectations, findings = build(
            spm={"7.8.0": (CDN + ZIP_7_8_0, HASH_A)},
            release_sums={"7.8.0": {ZIP_7_8_0: HASH_A, "NewRelic_XCFramework_Agent_7.8.0_dSYMs.zip": HASH_B}},
        )
        self.assertEqual((list(expectations), findings), ([P_7_8_0], []))

    def test_release_before_the_cutoff_without_sha256sums_is_fine(self):
        _, findings = build(spm={"7.7.11": (CDN + ZIP_7_7_11, HASH_A)}, tag_time=tag_lookup_fails)
        self.assertEqual(findings, [])

    def test_legacy_file_is_expected_with_its_pinned_hash(self):
        expectations, findings = build(pins={"legacy": {"ios_agent/NewRelic_iOS_Agent_6.14.0.zip": HASH_A}})
        self.assertEqual(findings, [])
        legacy = expectations["ios_agent/NewRelic_iOS_Agent_6.14.0.zip"]
        self.assertEqual((legacy.version, legacy.hashes), ((6, 14, 0), {"pinned legacy": HASH_A}))


def expectations_for(versions):
    return {
        f"NewRelic_XCFramework_Agent_{v}.zip": aim.Expectation(
            f"NewRelic_XCFramework_Agent_{v}.zip", aim.parse_version(v), {"spm": HASH_A}
        )
        for v in versions
    }


VERSIONS = ["7.7.9", "7.7.10", "7.7.11", "7.6.3", "7.5.11", "7.0.0", "6.14.0", "5.15.0", "3.412", "4.186.1"]


class SelectFilesTests(unittest.TestCase):
    def test_newest_releases_are_chosen_by_version_not_by_name(self):
        selected = aim.select_files(expectations_for(["7.7.9", "7.7.11", "7.7.10"]), newest=1, slot=0, slots=48)
        self.assertEqual(selected[0], "NewRelic_XCFramework_Agent_7.7.11.zip")

    def test_newest_releases_are_checked_in_every_slot(self):
        expectations = expectations_for(VERSIONS)
        newest = {
            "NewRelic_XCFramework_Agent_7.7.11.zip",
            "NewRelic_XCFramework_Agent_7.7.10.zip",
            "NewRelic_XCFramework_Agent_7.7.9.zip",
        }
        for slot in range(48):
            with self.subTest(slot=slot):
                self.assertTrue(newest <= set(aim.select_files(expectations, newest=3, slot=slot, slots=48)))

    def test_every_other_file_is_checked_exactly_once_per_rotation(self):
        expectations = expectations_for(VERSIONS)
        newest = {"NewRelic_XCFramework_Agent_7.7.11.zip", "NewRelic_XCFramework_Agent_7.7.10.zip"}
        seen = []
        for slot in range(4):
            seen += [name for name in aim.select_files(expectations, newest=2, slot=slot, slots=4) if name not in newest]
        self.assertEqual(sorted(seen), sorted(set(expectations) - newest))

    def test_check_all_returns_every_file(self):
        expectations = expectations_for(VERSIONS)
        self.assertEqual(
            sorted(aim.select_files(expectations, newest=2, slot=0, slots=48, check_all=True)),
            sorted(expectations),
        )


class RotationSlotTests(unittest.TestCase):
    def test_each_half_hour_of_a_day_gets_its_own_slot(self):
        midnight = datetime(2026, 12, 1, tzinfo=timezone.utc)
        slots = [aim.rotation_slot(midnight + timedelta(minutes=30 * i + 7), slots=48) for i in range(48)]
        self.assertEqual(sorted(slots), list(range(48)))

    def test_the_same_time_next_day_gets_the_same_slot(self):
        today = datetime(2026, 12, 1, 9, 37, tzinfo=timezone.utc)
        self.assertEqual(
            aim.rotation_slot(today, slots=48),
            aim.rotation_slot(today + timedelta(days=1), slots=48),
        )


import io  # noqa: E402
import urllib.error  # noqa: E402

SHA256_OF_ABC = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
S3 = "https://nr-downloads-main.s3.amazonaws.com/ios_agent/"


class FakeOpener:
    """Stands in for urllib.request.urlopen: each call returns the next body or raises the next error."""

    def __init__(self, *outcomes):
        self.outcomes = list(outcomes)
        self.urls = []

    def __call__(self, request, timeout):
        self.urls.append(request.full_url)
        outcome = self.outcomes.pop(0)
        if isinstance(outcome, Exception):
            raise outcome
        return io.BytesIO(outcome)


def http_error(code):
    return urllib.error.HTTPError("https://example.invalid", code, "error", {}, None)


class FetchSha256Tests(unittest.TestCase):
    def setUp(self):
        self.sleeps = []

    def fetch(self, opener):
        return aim.fetch_sha256("https://example.invalid/a.zip", opener=opener, sleep=self.sleeps.append)

    def test_hashes_the_response_body(self):
        self.assertEqual(self.fetch(FakeOpener(b"abc")), SHA256_OF_ABC)

    def test_not_found_is_missing_and_not_retried(self):
        opener = FakeOpener(http_error(404), b"abc")
        with self.assertRaises(aim.FetchError) as caught:
            self.fetch(opener)
        self.assertEqual((caught.exception.kind, len(opener.urls)), ("missing", 1))

    def test_the_http_status_is_kept(self):
        with self.assertRaises(aim.FetchError) as caught:
            self.fetch(FakeOpener(http_error(404)))
        self.assertEqual(caught.exception.status, 404)

    def test_forbidden_and_gone_are_missing(self):
        for code in (403, 410):
            with self.subTest(code=code), self.assertRaises(aim.FetchError) as caught:
                self.fetch(FakeOpener(http_error(code)))
            self.assertEqual(caught.exception.kind, "missing")

    def test_a_network_error_is_retried_once(self):
        opener = FakeOpener(urllib.error.URLError("connection reset"), b"abc")
        self.assertEqual(self.fetch(opener), SHA256_OF_ABC)
        self.assertEqual((len(opener.urls), len(self.sleeps)), (2, 1))

    def test_repeated_server_errors_are_unavailable(self):
        opener = FakeOpener(http_error(503), http_error(503), b"abc")
        with self.assertRaises(aim.FetchError) as caught:
            self.fetch(opener)
        self.assertEqual((caught.exception.kind, len(opener.urls)), ("unavailable", 2))

    def test_a_timeout_while_reading_is_unavailable(self):
        opener = FakeOpener(TimeoutError("read timed out"), TimeoutError("read timed out"))
        with self.assertRaises(aim.FetchError) as caught:
            self.fetch(opener)
        self.assertEqual(caught.exception.kind, "unavailable")


def tag_cannot_be_dated(expectation):
    raise aim.FetchError("unavailable", "HTTP 502", status=502)


class CheckServedTests(unittest.TestCase):
    def check(self, served, hashes=None, path=P_7_7_11, is_new=lambda expectation: None):
        requested = []

        def fetch(url):
            requested.append(url)
            outcome = served[url]
            if isinstance(outcome, Exception):
                raise outcome
            return outcome

        expectation = aim.Expectation(path, (7, 7, 11), hashes or {"spm": HASH_A, "pinned spm": HASH_A})
        return aim.check_served(expectation, fetch, is_new), requested

    def test_checks_the_s3_origin_then_the_cdn(self):
        findings, requested = self.check({CDN + ZIP_7_7_11: HASH_A, S3 + ZIP_7_7_11: HASH_A})
        self.assertEqual(findings, [])
        self.assertEqual(requested, [S3 + ZIP_7_7_11, CDN + ZIP_7_7_11])

    def test_a_staging_file_is_fetched_from_the_staging_folder(self):
        name = RC_7_7_4.split("/")[1]
        _, requested = self.check(
            {STAGING + name: HASH_A, "https://nr-downloads-main.s3.amazonaws.com/ios-v5/" + name: HASH_A},
            path=RC_7_7_4,
        )
        self.assertEqual(requested, ["https://nr-downloads-main.s3.amazonaws.com/ios-v5/" + name, STAGING + name])

    def test_a_file_s3_does_not_have_is_missing_and_not_requested_from_the_cdn(self):
        findings, requested = self.check({S3 + ZIP_7_7_11: aim.FetchError("missing", "HTTP 404")})
        self.assertEqual(kinds(findings), [("missing", P_7_7_11, "s3")])
        self.assertEqual(requested, [S3 + ZIP_7_7_11])

    def test_a_file_s3_does_not_have_is_pending_while_its_tag_is_new(self):
        findings, requested = self.check(
            {S3 + ZIP_7_7_11: aim.FetchError("missing", "HTTP 404")},
            is_new=lambda expectation: "newrelic/newrelic-ios-agent tagged 7.7.11 under 3 hours ago",
        )
        self.assertEqual(kinds(findings), [("pending", P_7_7_11, "s3")])
        self.assertIn("tagged 7.7.11 under 3 hours ago", findings[0].detail)
        self.assertEqual(requested, [S3 + ZIP_7_7_11])

    def test_a_cdn_404_for_a_file_s3_serves_is_missing_even_while_its_tag_is_new(self):
        findings, _ = self.check(
            {S3 + ZIP_7_7_11: HASH_A, CDN + ZIP_7_7_11: aim.FetchError("missing", "HTTP 404")},
            is_new=lambda expectation: "newrelic/newrelic-ios-agent tagged 7.7.11 under 3 hours ago",
        )
        self.assertEqual(kinds(findings), [("missing", P_7_7_11, "cdn")])

    def test_the_cdn_is_still_checked_when_s3_cannot_be_reached(self):
        findings, requested = self.check(
            {S3 + ZIP_7_7_11: aim.FetchError("unavailable", "timed out"), CDN + ZIP_7_7_11: HASH_A})
        self.assertEqual(kinds(findings), [("unavailable", P_7_7_11, "s3")])
        self.assertEqual(requested, [S3 + ZIP_7_7_11, CDN + ZIP_7_7_11])

    def test_the_cdn_is_not_requested_when_s3_cannot_be_reached_for_a_file_that_may_be_new(self):
        for is_new in (lambda expectation: "newrelic/newrelic-ios-agent tagged 7.7.11 under 3 hours ago", tag_cannot_be_dated):
            with self.subTest(is_new=is_new):
                findings, requested = self.check({S3 + ZIP_7_7_11: aim.FetchError("unavailable", "timed out")}, is_new=is_new)
                self.assertEqual(kinds(findings), [("unavailable", P_7_7_11, "s3")])
                self.assertEqual(requested, [S3 + ZIP_7_7_11])

    def test_a_file_s3_does_not_have_is_unavailable_when_its_tag_cannot_be_dated(self):
        findings, requested = self.check({S3 + ZIP_7_7_11: aim.FetchError("missing", "HTTP 404")}, is_new=tag_cannot_be_dated)
        self.assertEqual(kinds(findings), [("unavailable", P_7_7_11, "s3")])
        self.assertEqual(requested, [S3 + ZIP_7_7_11])

    def test_cdn_serving_different_bytes_is_a_mismatch(self):
        findings, _ = self.check({CDN + ZIP_7_7_11: HASH_B, S3 + ZIP_7_7_11: HASH_A})
        self.assertEqual(kinds(findings), [("mismatch", P_7_7_11, "cdn")])
        self.assertIn(HASH_B, findings[0].detail)
        self.assertIn(HASH_A, findings[0].detail)

    def test_a_check_that_cannot_complete_is_unavailable(self):
        findings, _ = self.check({CDN + ZIP_7_7_11: aim.FetchError("unavailable", "timed out"), S3 + ZIP_7_7_11: HASH_A})
        self.assertEqual(kinds(findings), [("unavailable", P_7_7_11, "cdn")])

    def test_bytes_matching_one_of_two_disagreeing_sources_add_no_finding(self):
        # The disagreement itself is already reported by build_expectations.
        findings, _ = self.check(
            {CDN + ZIP_7_7_11: HASH_A, S3 + ZIP_7_7_11: HASH_A},
            hashes={"spm": HASH_A, "pinned spm": HASH_B},
        )
        self.assertEqual(findings, [])


FINDINGS = [
    aim.Finding("mismatch", "a.zip", "cdn", "..."),
    aim.Finding("mismatch", "a.zip", "s3", "..."),
    aim.Finding("missing", "b.zip", "release", "..."),
    aim.Finding("unavailable", "c.zip", "s3", "..."),
    aim.Finding("pending", "d.zip", "release", "..."),
]


class SummarizeTests(unittest.TestCase):
    def test_counts_failures_and_errors_but_not_pending(self):
        self.assertEqual(
            aim.summarize(FINDINGS),
            {
                "failure_count": "3",
                "error_count": "1",
                "failing_files": "a.zip, b.zip",
                "failure_summary": "2 mismatch, 1 missing; files: a.zip, b.zip",
                "error_summary": "1 unavailable; files: c.zip",
                "simulated": "false",
            },
        )

    def test_nothing_found(self):
        self.assertEqual(
            aim.summarize([aim.Finding("pending", "d.zip", "release", "...")]),
            {
                "failure_count": "0",
                "error_count": "0",
                "failing_files": "none",
                "failure_summary": "none",
                "error_summary": "none",
                "simulated": "false",
            },
        )

    def test_a_simulated_run_says_so(self):
        outputs = aim.summarize([aim.Finding("mismatch", "a.zip", "cdn", "...")], simulated=True)
        self.assertEqual(outputs["simulated"], "true")
        self.assertEqual(outputs["failure_summary"], "SIMULATED: 1 mismatch; files: a.zip")


RUN = {"runUrl": "https://github.com/newrelic/newrelic-ios-agent/actions/runs/1", "runId": "1",
       "repository": "newrelic/newrelic-ios-agent"}
COMMON = {"monitor": "ios-agent-cdn-integrity-monitor", **RUN}


class BuildEventsTests(unittest.TestCase):
    def test_a_passing_run_sends_a_heartbeat(self):
        self.assertEqual(
            aim.build_events("success", {}, RUN),
            [{"eventType": "IOSAgentCDNIntegrityHeartbeat", **COMMON}],
        )

    def test_a_run_with_failures_sends_a_failure_event_and_a_heartbeat(self):
        outputs = aim.summarize(FINDINGS[:3])
        self.assertEqual(
            aim.build_events("failure", outputs, RUN),
            [{
                "eventType": "IOSAgentCDNIntegrityFailure", **COMMON,
                "failureCount": 3,
                "failingFiles": "a.zip, b.zip",
                "failureSummary": "2 mismatch, 1 missing; files: a.zip, b.zip",
                "simulated": False,
            }, {"eventType": "IOSAgentCDNIntegrityHeartbeat", **COMMON}],
        )

    def test_a_run_with_failures_and_errors_sends_both(self):
        events = aim.build_events("failure", aim.summarize(FINDINGS), RUN)
        self.assertEqual(
            [e["eventType"] for e in events],
            ["IOSAgentCDNIntegrityFailure", "IOSAgentCDNIntegrityCheckError", "IOSAgentCDNIntegrityHeartbeat"],
        )

    def test_a_run_with_only_errors_sends_a_check_error_and_a_heartbeat(self):
        self.assertEqual(
            aim.build_events("failure", aim.summarize(FINDINGS[3:]), RUN),
            [{
                "eventType": "IOSAgentCDNIntegrityCheckError", **COMMON,
                "errorCount": 1,
                "errorSummary": "1 unavailable; files: c.zip",
            }, {"eventType": "IOSAgentCDNIntegrityHeartbeat", **COMMON}],
        )

    def test_a_run_that_failed_before_reporting_sends_a_check_error(self):
        for result in ("failure", "cancelled"):
            with self.subTest(result=result):
                self.assertEqual(
                    aim.build_events(result, {"failure_count": "", "error_count": ""}, RUN),
                    [{
                        "eventType": "IOSAgentCDNIntegrityCheckError", **COMMON,
                        "errorCount": 0,
                        "errorSummary": f"the monitor job ended with '{result}' before reporting",
                    }],
                )

    def test_a_simulated_failure_is_marked_and_sends_no_heartbeat(self):
        outputs = aim.summarize([aim.Finding("mismatch", "a.zip", "cdn", "...")], simulated=True)
        events = aim.build_events("failure", outputs, RUN)
        self.assertEqual([(e["eventType"], e["simulated"]) for e in events], [("IOSAgentCDNIntegrityFailure", True)])


import json  # noqa: E402

API = "https://api.github.com"
RAW_SPM = "https://raw.githubusercontent.com/newrelic/newrelic-ios-agent-spm"
SPM_CONTENTS = f"{API}/repos/newrelic/newrelic-ios-agent-spm/contents/Package.swift?ref=refs/tags/"


class FakeGet:
    """Serves fixed responses by URL. An unknown URL fails the test, so it also checks what is fetched."""

    def __init__(self, responses):
        self.responses = responses
        self.urls = []

    def __call__(self, url):
        self.urls.append(url)
        outcome = self.responses[url]
        if isinstance(outcome, Exception):
            raise outcome
        return outcome if isinstance(outcome, bytes) else json.dumps(outcome).encode()


def contents(text):
    """The contents API response for a file, as GitHub returns it."""
    import base64
    encoded = base64.encodebytes(text.encode()).decode()
    return {"type": "file", "encoding": "base64", "size": len(text), "name": "Package.swift",
            "path": "Package.swift", "sha": "0" * 40, "content": encoded}


def tag(name):
    return {"name": name, "commit": {"sha": "0" * 40, "url": f"{API}/repos/x/commits/{'0' * 40}"},
            "zipball_url": "", "tarball_url": "", "node_id": ""}


class GithubListTests(unittest.TestCase):
    def test_follows_pages_until_a_short_page(self):
        get = FakeGet({
            f"{API}/repos/o/r/tags?per_page=100&page=1": [tag(str(i)) for i in range(100)],
            f"{API}/repos/o/r/tags?per_page=100&page=2": [tag("a"), tag("b"), tag("c")],
        })
        self.assertEqual(len(aim.github_list(get, "/repos/o/r/tags")), 103)
        self.assertEqual(len(get.urls), 2)


SPM_REPO = "newrelic/newrelic-ios-agent-spm"
AGENT_REPO = "newrelic/newrelic-ios-agent"
AGENT_CONTENTS = f"{API}/repos/{AGENT_REPO}/contents/Package.swift?ref=refs/tags/"


class LoadPackagesTests(unittest.TestCase):
    def test_reads_each_release_tag_manifest(self):
        get = FakeGet({
            f"{API}/repos/{SPM_REPO}/tags?per_page=100&page=1":
                [tag("7.7.11"), tag("7.7.11-rc.1"), tag("7.4.7-patched"), tag("7.0.0")],
            f"{SPM_CONTENTS}7.7.11": contents(PACKAGE_SWIFT_7_7_11),
            f"{SPM_CONTENTS}7.0.0": aim.FetchError("missing", "HTTP 404", status=404),
        })
        packages, without_manifest = aim.load_packages(get, SPM_REPO)
        self.assertEqual(packages, {"7.7.11": (CDN + ZIP_7_7_11, "00fac381ff7a9bca2ebb922fc39bd05a6a90dddb1dd4863ceaa63cbbf4ff7e1e")})
        self.assertEqual(without_manifest, ["7.0.0"])

    def test_reads_the_given_repo(self):
        get = FakeGet({
            f"{API}/repos/{AGENT_REPO}/tags?per_page=100&page=1": [tag("7.7.11")],
            f"{AGENT_CONTENTS}7.7.11": contents(PACKAGE_SWIFT_7_7_11),
        })
        packages, _ = aim.load_packages(get, AGENT_REPO)
        self.assertEqual(list(packages), ["7.7.11"])

    def test_a_forbidden_manifest_is_not_mistaken_for_a_missing_one(self):
        get = FakeGet({
            f"{API}/repos/{SPM_REPO}/tags?per_page=100&page=1": [tag("7.7.11")],
            f"{SPM_CONTENTS}7.7.11": aim.FetchError("missing", "HTTP 403", status=403),
        })
        with self.assertRaises(aim.FetchError):
            aim.load_packages(get, SPM_REPO)

    def test_a_manifest_that_cannot_be_fetched_stops_the_run(self):
        get = FakeGet({
            f"{API}/repos/{SPM_REPO}/tags?per_page=100&page=1": [tag("7.7.11")],
            f"{SPM_CONTENTS}7.7.11": aim.FetchError("unavailable", "HTTP 503"),
        })
        with self.assertRaises(aim.FetchError):
            aim.load_packages(get, SPM_REPO)


def release(tag_name, assets):
    return {"tag_name": tag_name, "draft": False, "prerelease": False,
            "assets": [{"name": n, "browser_download_url": u} for n, u in assets]}


RELEASES_URL = f"{API}/repos/newrelic/newrelic-ios-agent/releases?per_page=100&page=1"
SUMS_URL = "https://github.com/newrelic/newrelic-ios-agent/releases/download/7.8.0/SHA256SUMS"


class LoadReleaseSumsTests(unittest.TestCase):
    def test_reads_sha256sums_from_releases_that_have_one(self):
        get = FakeGet({
            RELEASES_URL: [
                release("7.8.0", [("NewRelic_XCFramework_Agent_7.8.0.zip", "https://x/zip"), ("SHA256SUMS", SUMS_URL)]),
                release("7.7.11", []),
            ],
            SUMS_URL: f"{HASH_A}  {ZIP_7_8_0}\n".encode(),
        })
        sums, findings = aim.load_release_sums(get)
        self.assertEqual((sums, findings), ({"7.8.0": {ZIP_7_8_0: HASH_A}}, []))

    def test_drafts_and_pre_releases_are_ignored(self):
        draft = release("7.9.0", [("SHA256SUMS", "https://x/draft")])
        draft["draft"] = True
        candidate = release("7.8.0-rc.1", [("SHA256SUMS", "https://x/rc")])
        candidate["prerelease"] = True
        sums, findings = aim.load_release_sums(FakeGet({RELEASES_URL: [draft, candidate]}))
        self.assertEqual((sums, findings), ({}, []))

    def test_a_malformed_sha256sums_is_a_mismatch(self):
        get = FakeGet({
            RELEASES_URL: [release("7.8.0", [("SHA256SUMS", SUMS_URL)])],
            SUMS_URL: b"not a checksum line\n",
        })
        sums, findings = aim.load_release_sums(get)
        self.assertEqual(sums, {})
        self.assertEqual(kinds(findings), [("mismatch", "7.8.0", "release")])

    def test_a_listed_sha256sums_that_is_gone_is_missing(self):
        get = FakeGet({
            RELEASES_URL: [release("7.8.0", [("SHA256SUMS", SUMS_URL)])],
            SUMS_URL: aim.FetchError("missing", "HTTP 404", status=404),
        })
        _, findings = aim.load_release_sums(get)
        self.assertEqual(kinds(findings), [("missing", "7.8.0", "release")])


class TagTimeTests(unittest.TestCase):
    REF = f"{API}/repos/{AGENT_REPO}/git/ref/tags/7.8.0"
    TAG_OBJECT = f"{API}/repos/{AGENT_REPO}/git/tags/{'1' * 40}"
    COMMIT = f"{API}/repos/{AGENT_REPO}/git/commits/{'2' * 40}"

    def test_an_annotated_tag_is_dated_by_its_tagger(self):
        get = FakeGet({
            self.REF: {"ref": "refs/tags/7.8.0", "object": {"type": "tag", "sha": "1" * 40}},
            self.TAG_OBJECT: {"tagger": {"date": "2026-12-01T10:30:00Z"}, "object": {"type": "commit", "sha": "2" * 40}},
            self.COMMIT: {"committer": {"date": "2026-11-29T08:00:00Z"}},
        })
        self.assertEqual(aim.tag_time(get, AGENT_REPO, "7.8.0"), datetime(2026, 12, 1, 10, 30, tzinfo=timezone.utc))

    def test_a_lightweight_tag_is_dated_by_its_commit(self):
        get = FakeGet({
            self.REF: {"ref": "refs/tags/7.8.0", "object": {"type": "commit", "sha": "2" * 40}},
            self.COMMIT: {"committer": {"date": "2026-12-01T09:00:00Z"}},
        })
        self.assertEqual(aim.tag_time(get, AGENT_REPO, "7.8.0"), datetime(2026, 12, 1, 9, 0, tzinfo=timezone.utc))

    def test_a_failed_lookup_raises(self):
        get = FakeGet({self.REF: aim.FetchError("unavailable", "HTTP 502")})
        with self.assertRaises(aim.FetchError):
            aim.tag_time(get, AGENT_REPO, "7.8.0")

    def test_an_unexpected_response_is_unavailable(self):
        get = FakeGet({self.REF: {"ref": "refs/tags/7.8.0"}})
        with self.assertRaises(aim.FetchError) as raised:
            aim.tag_time(get, AGENT_REPO, "7.8.0")
        self.assertEqual(raised.exception.kind, "unavailable")


class CocoaPodsTests(unittest.TestCase):
    def test_shard_of_the_pod(self):
        # md5("NewRelicAgent") starts with 1a2.
        self.assertEqual(aim.cocoapods_shard("NewRelicAgent"), ("1", "a", "2"))

    def test_versions_of_one_pod_from_the_shard_listing(self):
        text = "NewRelicAgentX/9.9.9\nNewRelicAgent/1.0.0/3.412/7.7.11\nOther/1.0\n"
        self.assertEqual(aim.parse_pod_versions(text, "NewRelicAgent"), ["1.0.0", "3.412", "7.7.11"])

    def test_legacy_files_are_the_pods_that_no_package_covers(self):
        base = "https://cdn.cocoapods.org/Specs/1/a/2/NewRelicAgent"
        get = FakeGet({
            "https://cdn.cocoapods.org/all_pods_versions_1_a_2.txt": b"NewRelicAgent/6.14.0/7.0.0/7.7.11\n",
            f"{base}/6.14.0/NewRelicAgent.podspec.json": {"source": {"http": CDN + "NewRelic_iOS_Agent_6.14.0.zip"}},
            f"{base}/7.0.0/NewRelicAgent.podspec.json": {"source": {"http": CDN + "NewRelic_XCFramework_Agent_7.0.0.zip"}},
            f"{base}/7.7.11/NewRelicAgent.podspec.json": {"source": {"http": CDN + ZIP_7_7_11}},
        })
        self.assertEqual(
            aim.load_legacy_files(get, packaged={P_7_7_11}),
            ["ios_agent/NewRelic_iOS_Agent_6.14.0.zip", "ios_agent/NewRelic_XCFramework_Agent_7.0.0.zip"],
        )

    def test_a_pod_downloaded_from_somewhere_else_is_an_error(self):
        base = "https://cdn.cocoapods.org/Specs/1/a/2/NewRelicAgent"
        get = FakeGet({
            "https://cdn.cocoapods.org/all_pods_versions_1_a_2.txt": b"NewRelicAgent/1.0.0\n",
            f"{base}/1.0.0/NewRelicAgent.podspec.json": {"source": {"git": "https://github.com/example/agent.git"}},
        })
        with self.assertRaises(ValueError):
            aim.load_legacy_files(get, packaged=set())


class FormatSha256SumsTests(unittest.TestCase):
    def test_sorted_by_version_and_readable_by_parse(self):
        sums = {
            "NewRelic_XCFramework_Agent_7.7.11.zip": HASH_A,
            "NewRelic_iOS_Agent_4.83.zip": HASH_B,
            "NewRelic_XCFramework_Agent_7.7.9.zip": HASH_B,
            "NewRelic_iOS_Agent_3.412.zip": HASH_A,
        }
        text = aim.format_sha256sums(sums)
        self.assertEqual(
            text,
            f"{HASH_A}  NewRelic_iOS_Agent_3.412.zip\n"
            f"{HASH_B}  NewRelic_iOS_Agent_4.83.zip\n"
            f"{HASH_B}  NewRelic_XCFramework_Agent_7.7.9.zip\n"
            f"{HASH_A}  NewRelic_XCFramework_Agent_7.7.11.zip\n",
        )
        self.assertEqual(aim.parse_sha256sums(text), sums)


import contextlib  # noqa: E402
import tempfile  # noqa: E402
from unittest import mock  # noqa: E402

CHECKSUM_7_7_11 = "00fac381ff7a9bca2ebb922fc39bd05a6a90dddb1dd4863ceaa63cbbf4ff7e1e"
SPM_TAGS_URL = f"{API}/repos/{SPM_REPO}/tags?per_page=100&page=1"
AGENT_TAGS_URL = f"{API}/repos/{AGENT_REPO}/tags?per_page=100&page=1"


def sources(**overrides):
    responses = {
        SPM_TAGS_URL: [tag("7.7.11")],
        f"{SPM_CONTENTS}7.7.11": contents(PACKAGE_SWIFT_7_7_11),
        AGENT_TAGS_URL: [tag("7.7.11")],
        f"{AGENT_CONTENTS}7.7.11": contents(PACKAGE_SWIFT_7_7_11),
        RELEASES_URL: [],
    }
    responses.update(overrides)
    return FakeGet(responses)


def serving(digest):
    fetched = []

    def fetch(url):
        fetched.append(url)
        return digest

    fetch.urls = fetched
    return fetch


def serving_files(outcomes):
    """Serves a hash or raises an error per URL. An unknown URL fails the test."""
    fetched = []

    def fetch(url):
        fetched.append(url)
        if isinstance(outcomes[url], Exception):
            raise outcomes[url]
        return outcomes[url]

    fetch.urls = fetched
    return fetch


PACKAGE_SWIFT_7_8_0 = PACKAGE_SWIFT_7_7_11.replace("7.7.11", "7.8.0").replace(CHECKSUM_7_7_11, HASH_A)
AGENT_REF_7_8_0 = f"{API}/repos/{AGENT_REPO}/git/ref/tags/7.8.0"
SERVED_7_7_11 = {S3 + ZIP_7_7_11: CHECKSUM_7_7_11, CDN + ZIP_7_7_11: CHECKSUM_7_7_11}


def with_agent_tag_7_8_0(hours_ago, committed_hours_ago=None):
    """The release flow tags newrelic-ios-agent first and copies the zip to ios_agent/ afterwards.
    Its tags are annotated, on the merge commit of the release PR."""
    def date(hours):
        return (NOW - timedelta(hours=hours)).strftime("%Y-%m-%dT%H:%M:%SZ")
    committed = date(hours_ago if committed_hours_ago is None else committed_hours_ago)
    return sources(**{
        AGENT_TAGS_URL: [tag("7.8.0"), tag("7.7.11")],
        f"{AGENT_CONTENTS}7.8.0": contents(PACKAGE_SWIFT_7_8_0),
        AGENT_REF_7_8_0: {"ref": "refs/tags/7.8.0", "object": {"type": "tag", "sha": "1" * 40}},
        f"{API}/repos/{AGENT_REPO}/git/tags/{'1' * 40}":
            {"tagger": {"date": date(hours_ago)}, "object": {"type": "commit", "sha": "2" * 40}},
        f"{API}/repos/{AGENT_REPO}/git/commits/{'2' * 40}": {"committer": {"date": committed}},
        f"{API}/repos/{AGENT_REPO}/commits/7.8.0": {"sha": "2" * 40, "commit": {"committer": {"date": committed}}},
    })


class RunCheckTests(unittest.TestCase):
    def run_check(self, get, fetch, **options):
        pins = {"spm": {P_7_7_11: CHECKSUM_7_7_11}, "agent": {P_7_7_11: CHECKSUM_7_7_11}, "legacy": {}}
        return aim.run_check(get, fetch, pins=pins, now=NOW, **options)

    def test_a_clean_run_passes(self):
        fetch = serving(CHECKSUM_7_7_11)
        result = self.run_check(sources(), fetch)
        self.assertEqual((result.exit_code, result.outputs["failure_count"]), (0, "0"))
        self.assertEqual(fetch.urls, [S3 + ZIP_7_7_11, CDN + ZIP_7_7_11])

    def test_a_release_tagged_before_its_zip_is_uploaded_is_pending(self):
        get = with_agent_tag_7_8_0(hours_ago=1)
        fetch = serving_files({**SERVED_7_7_11, S3 + ZIP_7_8_0: aim.FetchError("missing", "HTTP 404", status=404)})
        result = self.run_check(get, fetch)
        self.assertEqual((result.exit_code, result.outputs["failure_count"]), (0, "0"))
        self.assertEqual(sorted(kinds(result.findings)), [("pending", P_7_8_0, "release"), ("pending", P_7_8_0, "s3")])
        self.assertNotIn(CDN + ZIP_7_8_0, fetch.urls)
        self.assertEqual(get.urls.count(AGENT_REF_7_8_0), 1)

    def test_a_release_tagged_days_after_its_merge_commit_is_pending(self):
        get = with_agent_tag_7_8_0(hours_ago=1, committed_hours_ago=48)
        fetch = serving_files({**SERVED_7_7_11, S3 + ZIP_7_8_0: aim.FetchError("missing", "HTTP 404", status=404)})
        result = self.run_check(get, fetch)
        self.assertEqual((result.exit_code, result.outputs["failure_count"]), (0, "0"))
        self.assertEqual(sorted(kinds(result.findings)), [("pending", P_7_8_0, "release"), ("pending", P_7_8_0, "s3")])

    def test_a_new_release_whose_tag_cannot_be_dated_is_a_check_error_not_a_failure(self):
        get = with_agent_tag_7_8_0(hours_ago=1)
        get.responses[AGENT_REF_7_8_0] = aim.FetchError("unavailable", "HTTP 502", status=502)
        fetch = serving_files({**SERVED_7_7_11, S3 + ZIP_7_8_0: aim.FetchError("missing", "HTTP 404", status=404)})
        result = self.run_check(get, fetch)
        self.assertEqual((result.exit_code, result.outputs["failure_count"], result.outputs["error_count"]), (1, "0", "2"))
        self.assertNotIn(CDN + ZIP_7_8_0, fetch.urls)
        self.assertEqual(get.urls.count(AGENT_REF_7_8_0), 1)

    def test_a_zip_still_not_uploaded_three_hours_after_its_tag_fails(self):
        fetch = serving_files({**SERVED_7_7_11, S3 + ZIP_7_8_0: aim.FetchError("missing", "HTTP 404", status=404)})
        result = self.run_check(with_agent_tag_7_8_0(hours_ago=5), fetch)
        self.assertEqual((result.exit_code, result.outputs["failure_summary"]), (1, f"1 missing; files: {P_7_8_0}"))
        self.assertIn(("pending", P_7_8_0, "release"), kinds(result.findings))

    def test_a_release_still_without_sha256sums_a_day_after_its_tag_fails(self):
        fetch = serving_files({**SERVED_7_7_11, S3 + ZIP_7_8_0: HASH_A, CDN + ZIP_7_8_0: HASH_A})
        result = self.run_check(with_agent_tag_7_8_0(hours_ago=25), fetch)
        self.assertEqual((result.exit_code, result.outputs["failure_summary"]), (1, f"1 missing; files: {P_7_8_0}"))
        self.assertIn(("missing", P_7_8_0, "release"), kinds(result.findings))

    def test_a_checksum_changed_in_the_agent_repo_fails(self):
        changed = PACKAGE_SWIFT_7_7_11.replace(CHECKSUM_7_7_11, HASH_B)
        result = self.run_check(sources(**{f"{AGENT_CONTENTS}7.7.11": contents(changed)}), serving(CHECKSUM_7_7_11))
        self.assertEqual((result.exit_code, result.outputs["failure_summary"]),
                         (1, f"1 mismatch; files: {P_7_7_11}"))

    def test_a_simulated_mismatch_fails_the_real_check(self):
        result = self.run_check(sources(), serving(CHECKSUM_7_7_11), simulate_mismatch=True)
        self.assertEqual(result.exit_code, 1)
        self.assertEqual(result.outputs["failure_summary"], f"SIMULATED: 2 mismatch; files: {P_7_7_11}")
        self.assertEqual(result.outputs["simulated"], "true")

    def test_served_bytes_that_differ_fail(self):
        result = self.run_check(sources(), serving(HASH_B))
        self.assertEqual((result.exit_code, result.outputs["failure_summary"]),
                         (1, f"2 mismatch; files: {P_7_7_11}"))

    def test_an_unreadable_agent_repo_is_a_check_error(self):
        fetch = serving(CHECKSUM_7_7_11)
        result = self.run_check(sources(**{AGENT_TAGS_URL: aim.FetchError("unavailable", "HTTP 502")}), fetch)
        self.assertEqual((result.exit_code, result.outputs["error_count"]), (1, "1"))
        self.assertEqual(fetch.urls, [])

    def test_hash_sources_that_cannot_be_read_are_a_check_error(self):
        fetch = serving(CHECKSUM_7_7_11)
        result = self.run_check(sources(**{SPM_TAGS_URL: aim.FetchError("unavailable", "HTTP 502")}), fetch)
        self.assertEqual((result.exit_code, result.outputs["error_count"], result.outputs["failure_count"]), (1, "1", "0"))
        self.assertEqual(fetch.urls, [])


class RecordingOpener(FakeOpener):
    def __call__(self, request, timeout):
        self.requests = getattr(self, "requests", []) + [request]
        return super().__call__(request, timeout)


class MakeGetTests(unittest.TestCase):
    def test_the_token_is_sent_only_to_the_github_api(self):
        opener = RecordingOpener(b"[]", b"x", b"y")
        get = aim.make_get("secret-token", opener=opener, sleep=lambda s: None)
        get(f"{API}/repos/o/r/tags")
        get(f"{RAW_SPM}/refs/tags/7.7.11/Package.swift")
        get(SUMS_URL)
        self.assertEqual(
            [r.get_header("Authorization") for r in opener.requests],
            ["Bearer secret-token", None, None],
        )

    def test_not_found_is_missing(self):
        get = aim.make_get(None, opener=FakeOpener(http_error(404)), sleep=lambda s: None)
        with self.assertRaises(aim.FetchError) as caught:
            get(f"{RAW_SPM}/refs/tags/7.0.0/Package.swift")
        self.assertEqual(caught.exception.kind, "missing")


class WriteOutputsTests(unittest.TestCase):
    def test_appends_one_line_per_output(self):
        with tempfile.NamedTemporaryFile("w+", delete=False) as handle:
            handle.write("earlier=1\n")
        aim.write_outputs(handle.name, {"failure_count": "1", "failure_summary": "1 mismatch;\nfiles: a.zip"})
        with open(handle.name) as written:
            self.assertEqual(written.read(), "earlier=1\nfailure_count=1\nfailure_summary=1 mismatch; files: a.zip\n")
        os.unlink(handle.name)


class EventsCommandTests(unittest.TestCase):
    def test_prints_the_events_for_the_finished_job(self):
        env = {"GITHUB_SERVER_URL": "https://github.com", "GITHUB_REPOSITORY": "newrelic/newrelic-ios-agent",
               "GITHUB_RUN_ID": "1"}
        printed = io.StringIO()
        with mock.patch.dict(os.environ, env), contextlib.redirect_stdout(printed):
            code = aim.main(["events", "--monitor-result", "success", "--outputs-json", "{}"])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(printed.getvalue()), [{"eventType": "IOSAgentCDNIntegrityHeartbeat", **COMMON}])


PINS = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "integrity")


class PinnedFilesTests(unittest.TestCase):
    """The monitor stops on a malformed pin file, so a bad edit must fail here first."""

    def read(self, name):
        with open(os.path.join(PINS, name)) as handle:
            return aim.parse_sha256sums(handle.read())

    def test_pinned_files_parse_and_list_files_in_the_download_folders(self):
        pins = {key: self.read(name) for key, name in aim.PIN_FILES.items()}
        self.assertEqual(set(pins), {"spm", "agent", "legacy"})
        for key, pinned in pins.items():
            self.assertTrue(pinned, key)
            for path in pinned:
                with self.subTest(key=key, path=path):
                    self.assertEqual(aim.path_from_url(aim.CDN_ROOT + path), path)

    def test_repos_pinning_the_same_file_agree_and_legacy_files_are_pinned_once(self):
        spm, agent, legacy = (self.read(aim.PIN_FILES[key]) for key in ("spm", "agent", "legacy"))
        for path in set(spm) & set(agent):
            with self.subTest(path=path):
                self.assertEqual(spm[path], agent[path])
        self.assertEqual(set(legacy) & (set(spm) | set(agent)), set())


import re  # noqa: E402

WORKFLOW = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "workflows", "cdn-integrity-monitor.yml")


class AlertPathTests(unittest.TestCase):
    """Runs the check command, hands its outputs to the events command the way the workflow does,
    and compares the event with what the alert conditions query."""

    def run_workflow(self, fetch):
        with tempfile.TemporaryDirectory() as directory:
            pins = os.path.join(directory, "pins")
            os.mkdir(pins)
            for name in aim.PIN_FILES.values():
                open(os.path.join(pins, name), "w").close()
            output = os.path.join(directory, "github_output")
            open(output, "w").close()
            env = {"GITHUB_OUTPUT": output, "GITHUB_SERVER_URL": "https://github.com",
                   "GITHUB_REPOSITORY": "newrelic/newrelic-ios-agent", "GITHUB_RUN_ID": "1"}
            with mock.patch.dict(os.environ, env), mock.patch.object(aim, "make_get", return_value=sources()), \
                    mock.patch.object(aim, "fetch_sha256", fetch), contextlib.redirect_stdout(io.StringIO()):
                code = aim.main(["check", "--pins", pins])
            with open(output) as handle:
                written = dict(line.rstrip("\n").split("=", 1) for line in handle)
            # The notify job sees only the outputs the monitor job declares, and a failed check step
            # fails the monitor job.
            with open(WORKFLOW) as handle:
                declared = re.findall(r"^\s+(\w+): \$\{\{ steps\.check\.outputs\.(\w+) \}\}", handle.read(), re.M)
            outputs = {name: written.get(step, "") for name, step in declared}
            printed = io.StringIO()
            with mock.patch.dict(os.environ, env), contextlib.redirect_stdout(printed):
                aim.main(["events", "--monitor-result", "failure" if code else "success",
                          "--outputs-json", json.dumps(outputs)])
        return json.loads(printed.getvalue())

    def test_served_bytes_that_differ_send_a_failure_event(self):
        self.assertEqual(self.run_workflow(serving(HASH_B)), [{
            "eventType": "IOSAgentCDNIntegrityFailure", **COMMON, "failureCount": 2, "failingFiles": P_7_7_11,
            "failureSummary": f"2 mismatch; files: {P_7_7_11}", "simulated": False,
        }, {"eventType": "IOSAgentCDNIntegrityHeartbeat", **COMMON}])

    def test_a_clean_run_sends_a_heartbeat(self):
        self.assertEqual(self.run_workflow(serving(CHECKSUM_7_7_11)),
                         [{"eventType": "IOSAgentCDNIntegrityHeartbeat", **COMMON}])


if __name__ == "__main__":
    unittest.main()
