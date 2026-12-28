#!/usr/bin/env python3
"""Evaluate an overhead bench run and decide PASS, BLOCK or GATED.

Exit codes:
  0  PASS   every gated metric is shown to be within its limit
  2  BLOCK  a metric is over its limit, and the paired bootstrap says the increase is real
  3  GATED  not enough evidence to decide: too few paired rounds, failed launches, an agent
            arm that never reached the collector, or a confidence interval that straddles the limit
  1  usage or input error

BLOCK takes priority over GATED. Missing evidence is never a PASS.

Comparisons are paired by round: round i of the candidate arm is compared with round i of
the baseline arm, since both ran back to back in that round.
"""

import argparse
import json
import math
import random
import sys
from pathlib import Path

PASS, BLOCK, GATED = "PASS", "BLOCK", "GATED"
EXIT = {PASS: 0, BLOCK: 2, GATED: 3}

# Starting limits, borrowed from Caliper APM's published SDK overhead bar. The team should
# set its own before this gates anything.
DEFAULT_CONFIG = {
    "min_rounds": 20,
    "max_missing": 0,
    "bootstrap_iterations": 5000,
    "confidence": 0.95,
    "seed": 1,
    "comparisons": [["off", "agent"], ["agent", "agent_sr"]],
    "metrics": {
        "launch_ms": {"stat": "p95", "max_delta": 15, "max_delta_pct": 1.5, "unit": "ms",
                      "label": "Cold launch to first frame"},
        "footprint_mib": {"stat": "p50", "max_delta": 4, "unit": "MiB",
                          "label": "phys_footprint after settle"},
        "cpu_settle_pct": {"stat": "p50", "max_delta": 1.0, "unit": "pp",
                           "label": "CPU while idle after launch (% of one core)"},
    },
    "report_only": {
        "premain_ms": {"stat": "p50", "unit": "ms", "label": "Process start to main"},
        "did_finish_ms": {"stat": "p50", "unit": "ms", "label": "didFinishLaunching duration"},
        "cpu_launch_ms": {"stat": "p50", "unit": "ms", "label": "CPU time until first frame"},
        "footprint_peak_mib": {"stat": "p95", "unit": "MiB", "label": "Peak phys_footprint"},
    },
}


def percentile(values, p):
    """Nearest-rank percentile: always an observed value, never interpolated."""
    if not values:
        raise ValueError("percentile of no values")
    ordered = sorted(values)
    rank = max(1, math.ceil(p / 100 * len(ordered)))
    return ordered[rank - 1]


def stat_value(values, stat):
    return percentile(values, float(stat.lstrip("p")))


def paired_bootstrap(base, cand, stat, iterations, confidence, rng):
    """Percentile CI for stat(cand) - stat(base), resampling whole rounds."""
    n = len(base)
    deltas = []
    for _ in range(iterations):
        idx = [rng.randrange(n) for _ in range(n)]
        deltas.append(stat_value([cand[i] for i in idx], stat) - stat_value([base[i] for i in idx], stat))
    deltas.sort()
    tail = (1 - confidence) / 2
    low = deltas[max(0, math.floor(tail * iterations))]
    high = deltas[min(iterations - 1, math.ceil((1 - tail) * iterations) - 1)]
    return low, high


def load(run_dir):
    meta = json.loads((run_dir / "meta.json").read_text())
    runs = [json.loads(line) for line in (run_dir / "runs.jsonl").read_text().splitlines() if line.strip()]
    return meta, runs


def run_problem(run):
    """Why a measured run can't be used as evidence, or None."""
    if run["status"] != "ok":
        return run["status"]
    m = run.get("metrics", {})
    if m.get("arm") != run["arm"]:
        return "result arm mismatch"
    starts_agent = run["arm"] != "off"
    if m.get("agent_started") != starts_agent:
        return "agent start state does not match the arm"
    if starts_agent and run.get("collector_connects", 0) < 1:
        return "agent never connected to the stub collector"
    if not starts_agent and run.get("collector_requests", 0) > 0:
        return "off arm sent requests to the collector"
    return None


def evaluate(meta, runs, config):
    measured = [r for r in runs if not r.get("warmup")]
    rounds = sorted({r["round"] for r in measured})
    by_arm_round = {(r["arm"], r["round"]): r for r in measured}
    problems = []
    for r in measured:
        why = run_problem(r)
        if why:
            problems.append({"arm": r["arm"], "round": r["round"], "problem": why})
    bad = {(p["arm"], p["round"]) for p in problems}
    rng = random.Random(config["seed"])

    comparisons = []
    for base_arm, cand_arm in config["comparisons"]:
        if base_arm not in meta["arms"] or cand_arm not in meta["arms"]:
            continue
        missing = [i for i in rounds if (base_arm, i) in bad or (cand_arm, i) in bad
                   or (base_arm, i) not in by_arm_round or (cand_arm, i) not in by_arm_round]
        usable = [i for i in rounds if i not in missing]
        results = []
        for name, spec in list(config["metrics"].items()) + list(config["report_only"].items()):
            gated_metric = name in config["metrics"]
            pairs = [(by_arm_round[(base_arm, i)]["metrics"].get(name),
                      by_arm_round[(cand_arm, i)]["metrics"].get(name)) for i in usable]
            pairs = [(b, c) for b, c in pairs if b is not None and c is not None]
            row = {"metric": name, "label": spec["label"], "stat": spec["stat"], "unit": spec["unit"],
                   "gated": gated_metric, "n": len(pairs), "missing": len(rounds) - len(pairs)}
            if not pairs:
                row.update(verdict=GATED if gated_metric else None, reason="no paired values")
                results.append(row)
                continue
            base = [b for b, _ in pairs]
            cand = [c for _, c in pairs]
            row["baseline"] = stat_value(base, spec["stat"])
            row["candidate"] = stat_value(cand, spec["stat"])
            row["delta"] = row["candidate"] - row["baseline"]
            row["ci_low"], row["ci_high"] = paired_bootstrap(
                base, cand, spec["stat"], config["bootstrap_iterations"], config["confidence"], rng)
            if gated_metric:
                limit = spec["max_delta"]
                if "max_delta_pct" in spec:
                    limit = max(limit, row["baseline"] * spec["max_delta_pct"] / 100)
                row["limit"] = limit
                row["verdict"], row["reason"] = metric_verdict(row, config)
            results.append(row)
        comparisons.append({"baseline": base_arm, "candidate": cand_arm, "rounds": len(rounds),
                            "usable_rounds": len(usable), "metrics": results})

    verdicts = [m["verdict"] for c in comparisons for m in c["metrics"] if m["gated"]]
    if not comparisons:
        overall = GATED
    elif BLOCK in verdicts:
        overall = BLOCK
    elif GATED in verdicts:
        overall = GATED
    else:
        overall = PASS
    return {"verdict": overall, "comparisons": comparisons, "problems": problems, "meta": meta,
            "config": config}


def metric_verdict(row, config):
    if row["missing"] > config["max_missing"]:
        return GATED, f"{row['missing']} round(s) missing or unusable (max {config['max_missing']})"
    if row["n"] < config["min_rounds"]:
        return GATED, f"{row['n']} paired rounds, need {config['min_rounds']}"
    if row["delta"] > row["limit"] and row["ci_low"] > 0:
        return BLOCK, "over the limit, and the increase is outside the noise"
    if row["ci_high"] <= row["limit"]:
        return PASS, "confidence interval is within the limit"
    return GATED, "confidence interval straddles the limit; run more rounds or reduce noise"


def fmt(value, unit):
    if value is None:
        return "–"
    return f"{value:+.2f} {unit}" if unit else f"{value:.2f}"


def markdown(report):
    meta = report["meta"]
    lines = [f"# Agent overhead bench: **{report['verdict']}**", ""]
    app, dev = meta["app"], meta["device"]
    git = meta.get("git") or {}
    lines += [
        f"- App: `{app['bundle_id']}` {app.get('version')} ({app.get('build')}), "
        f"executable sha256 `{app['executable_sha256'][:16]}…`",
        f"- Revision: `{git.get('sha', 'unknown')[:12]}`{' (dirty working tree)' if git.get('dirty') else ''}",
        f"- Device: {dev['name']} {dev['runtime']} ({meta['kind']}), {meta.get('xcode')}, "
        f"host {meta['host']['machine']} macOS {meta['host']['macos']}",
        f"- Plan: {meta['rounds']} rounds + {meta['warmup_rounds']} warmup, arms {', '.join(meta['arms'])}, "
        f"shuffled with seed {meta['seed']}, settle {meta['settle_s']} s",
        "",
    ]
    if not meta.get("session_replay_uploads_reach_stub", True):
        lines += [f"> Stub collector ran on port {meta.get('collector_port')}, not 8080: session replay uploads "
                  "failed over HTTPS, so `agent_sr` numbers leave out the upload work.", ""]
    if meta["kind"] == "simulator":
        lines += ["> Simulator run: timings depend on the host Mac. Use it to compare arms on one machine, "
                  "not as a device overhead number.", ""]
    conf = int(report["config"]["confidence"] * 100)
    for c in report["comparisons"]:
        lines += [f"## `{c['candidate']}` vs `{c['baseline']}` ({c['usable_rounds']}/{c['rounds']} rounds usable)", "",
                  f"| Metric | Stat | Baseline | Candidate | Delta | {conf}% CI | Limit | Verdict |",
                  "|---|---|---:|---:|---:|---|---:|---|"]
        for m in c["metrics"]:
            if "delta" not in m:
                lines.append(f"| {m['label']} | {m['stat']} | – | – | – | – | – | {m.get('verdict') or 'report only'}: {m['reason']} |")
                continue
            u = m["unit"]
            ci = f"[{m['ci_low']:+.2f}, {m['ci_high']:+.2f}]"
            limit = f"{m['limit']:.2f} {u}" if m["gated"] else "–"
            verdict = f"**{m['verdict']}**: {m['reason']}" if m["gated"] else "report only"
            lines.append(f"| {m['label']} | {m['stat']} | {m['baseline']:.2f} {u} | {m['candidate']:.2f} {u} "
                         f"| {fmt(m['delta'], u)} | {ci} | {limit} | {verdict} |")
        lines.append("")
    if report["problems"]:
        lines += ["## Unusable runs", "", "| Arm | Round | Problem |", "|---|---:|---|"]
        lines += [f"| {p['arm']} | {p['round']} | {p['problem']} |" for p in report["problems"]]
        lines.append("")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("run_dir", type=Path, help="directory with meta.json and runs.jsonl")
    parser.add_argument("--config", type=Path, help="JSON overriding DEFAULT_CONFIG keys")
    parser.add_argument("--markdown", type=Path, help="write the markdown report here")
    parser.add_argument("--json", type=Path, help="write the full report as JSON here")
    args = parser.parse_args()
    try:
        meta, runs = load(args.run_dir)
        config = dict(DEFAULT_CONFIG)
        if args.config:
            config.update(json.loads(args.config.read_text()))
    except (OSError, json.JSONDecodeError, KeyError) as e:
        print(f"error: {e}", file=sys.stderr)
        return 1
    report = evaluate(meta, runs, config)
    text = markdown(report)
    print(text)
    if args.markdown:
        args.markdown.write_text(text + "\n")
    if args.json:
        args.json.write_text(json.dumps(report, indent=2) + "\n")
    return EXIT[report["verdict"]]


if __name__ == "__main__":
    sys.exit(main())
