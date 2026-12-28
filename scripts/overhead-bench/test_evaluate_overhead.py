"""Tests for evaluate_overhead.py, using synthetic runs.

These check the decision logic only. They say nothing about the agent's real overhead.

  python3 scripts/overhead-bench/test_evaluate_overhead.py
"""

import copy
import random
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import evaluate_overhead as ev  # noqa: E402

META = {"arms": ["off", "agent"], "kind": "simulator", "rounds": 25}


def config(**overrides):
    c = copy.deepcopy(ev.DEFAULT_CONFIG)
    c["comparisons"] = [["off", "agent"]]
    c["metrics"] = {"launch_ms": {"stat": "p95", "max_delta": 15, "max_delta_pct": 1.5,
                                  "unit": "ms", "label": "launch"}}
    c["report_only"] = {}
    c["bootstrap_iterations"] = 1000
    c.update(overrides)
    return c


def runs(agent_offset, rounds=25, noise=2.0, seed=7):
    rng = random.Random(seed)
    out = []
    for i in range(rounds):
        base = 500 + rng.gauss(0, noise)
        for arm, value in (("off", base), ("agent", base + agent_offset + rng.gauss(0, noise))):
            out.append({"arm": arm, "round": i, "warmup": False, "status": "ok",
                        "collector_connects": 1 if arm == "agent" else 0,
                        "collector_requests": 2 if arm == "agent" else 0,
                        "metrics": {"arm": arm, "agent_started": arm == "agent", "launch_ms": value}})
    return out


def verdict(data, **overrides):
    return ev.evaluate(META, data, config(**overrides))


class PercentileTests(unittest.TestCase):
    def test_nearest_rank_returns_an_observed_value(self):
        values = list(range(1, 26))
        self.assertEqual(ev.percentile(values, 95), 24)
        self.assertEqual(ev.percentile(values, 50), 13)
        self.assertEqual(ev.percentile([7], 95), 7)

    def test_empty_input_raises(self):
        with self.assertRaises(ValueError):
            ev.percentile([], 50)


class VerdictTests(unittest.TestCase):
    def test_small_overhead_passes(self):
        self.assertEqual(verdict(runs(agent_offset=3))["verdict"], ev.PASS)

    def test_large_overhead_blocks(self):
        report = verdict(runs(agent_offset=40))
        self.assertEqual(report["verdict"], ev.BLOCK)
        self.assertGreater(report["comparisons"][0]["metrics"][0]["ci_low"], 0)

    def test_percentage_limit_applies_when_larger(self):
        # 1.5% of a ~2000 ms baseline is ~30 ms, so a 20 ms increase is within the limit.
        data = runs(agent_offset=20)
        for r in data:
            r["metrics"]["launch_ms"] += 1500
        self.assertEqual(verdict(data)["verdict"], ev.PASS)

    def test_noise_straddling_the_limit_is_gated_not_passed(self):
        # Two slow agent launches out of 25 put the P95 over the limit, but resampling
        # often leaves them out, so the interval reaches down to zero: not proven either way.
        data = runs(agent_offset=0, noise=0)
        for r in data:
            if r["arm"] == "agent" and r["round"] in (4, 17):
                r["metrics"]["launch_ms"] += 25
        report = verdict(data)
        self.assertEqual(report["verdict"], ev.GATED)
        self.assertIn("straddles", report["comparisons"][0]["metrics"][0]["reason"])

    def test_too_few_rounds_is_gated(self):
        report = verdict(runs(agent_offset=0, rounds=5))
        self.assertEqual(report["verdict"], ev.GATED)

    def test_failed_launch_is_gated_even_with_a_clean_delta(self):
        data = runs(agent_offset=0)
        data[3]["status"] = "timeout"
        del data[3]["metrics"]
        report = verdict(data)
        self.assertEqual(report["verdict"], ev.GATED)
        self.assertEqual(report["problems"][0]["problem"], "timeout")

    def test_agent_that_never_connected_is_not_evidence(self):
        data = runs(agent_offset=0)
        for r in data:
            if r["arm"] == "agent":
                r["collector_connects"] = 0
        report = verdict(data)
        self.assertEqual(report["verdict"], ev.GATED)
        self.assertEqual(report["comparisons"][0]["usable_rounds"], 0)

    def test_off_arm_that_talked_to_the_collector_is_not_evidence(self):
        data = runs(agent_offset=0)
        data[0]["collector_requests"] = 1
        self.assertEqual(verdict(data)["problems"][0]["problem"], "off arm sent requests to the collector")

    def test_block_wins_over_gated(self):
        c = config()
        c["metrics"]["footprint_mib"] = {"stat": "p50", "max_delta": 4, "unit": "MiB", "label": "mem"}
        report = ev.evaluate(META, runs(agent_offset=40), c)  # no footprint values -> GATED
        self.assertEqual(report["verdict"], ev.BLOCK)

    def test_warmup_rounds_are_ignored(self):
        data = runs(agent_offset=3)
        data.append({"arm": "agent", "round": -1, "warmup": True, "status": "timeout"})
        self.assertEqual(verdict(data)["verdict"], ev.PASS)

    def test_markdown_renders(self):
        meta = dict(META, app={"bundle_id": "x", "executable_sha256": "0" * 64}, device={"name": "d", "runtime": "r"},
                    host={"machine": "arm64", "macos": "26"}, warmup_rounds=2, seed=1, settle_s=10)
        report = ev.evaluate(meta, runs(agent_offset=3), config())
        self.assertIn("**PASS**", ev.markdown(report))


if __name__ == "__main__":
    unittest.main()
