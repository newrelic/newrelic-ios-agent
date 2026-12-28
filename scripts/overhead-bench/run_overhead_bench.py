#!/usr/bin/env python3
"""Run the agent overhead benchmark: repeated cold launches of NRTestApp in each arm.

Each round launches every arm once, in a seeded shuffled order, so slow drift on the
host (thermal state, background load) spreads across arms instead of biasing one.
The app measures itself (OverheadBenchProbe.swift) and writes one JSON file per launch.
Failed or timed-out launches are recorded, never dropped; the evaluator decides what
they mean.

Example:
  python3 scripts/overhead-bench/run_overhead_bench.py \\
      --app /tmp/nrbench-dd/Build/Products/Release-iphonesimulator/NRTestApp.app \\
      --rounds 25 --out .bench/2026-12-23
  python3 scripts/overhead-bench/evaluate_overhead.py .bench/2026-12-23
"""

import argparse
import hashlib
import json
import os
import platform
import plistlib
import random
import socket
import subprocess
import sys
import time
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from bench_collector import BenchCollector  # noqa: E402

ARMS = ("off", "agent", "agent_sr")


def run(cmd, check=True, env=None):
    return subprocess.run(cmd, check=check, capture_output=True, text=True, env=env)


def sha256(path):
    digest = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


def resolve_device(device):
    devices = json.loads(run(["xcrun", "simctl", "list", "-j", "devices"]).stdout)["devices"]
    for runtime, entries in devices.items():
        for d in entries:
            if (device == "booted" and d["state"] == "Booted") or d["udid"] == device:
                if d["state"] != "Booted":
                    sys.exit(f"simulator {d['udid']} is not booted")
                return {"udid": d["udid"], "name": d["name"], "runtime": runtime.rsplit(".", 1)[-1]}
    sys.exit(f"no booted simulator matches {device!r}")


def app_metadata(app):
    info = plistlib.loads((app / "Info.plist").read_bytes())
    executable = app / info["CFBundleExecutable"]
    meta = {
        "bundle_id": info["CFBundleIdentifier"],
        "version": info.get("CFBundleShortVersionString"),
        "build": info.get("CFBundleVersion"),
        "executable_sha256": sha256(executable),
        "executable_bytes": executable.stat().st_size,
        "app_bytes": sum(p.stat().st_size for p in app.rglob("*") if p.is_file()),
    }
    framework = app / "Frameworks" / "NewRelic.framework" / "NewRelic"
    if framework.exists():
        meta["newrelic_framework_sha256"] = sha256(framework)
        meta["newrelic_framework_bytes"] = framework.stat().st_size
    return meta


def git_revision():
    try:
        sha = run(["git", "rev-parse", "HEAD"]).stdout.strip()
        dirty = bool(run(["git", "status", "--porcelain", "--untracked-files=no"]).stdout.strip())
        return {"sha": sha, "dirty": dirty}
    except (subprocess.CalledProcessError, FileNotFoundError):
        return None


def port_in_use(port):
    with socket.socket() as s:
        s.settimeout(0.5)
        return s.connect_ex(("127.0.0.1", port)) == 0


def launch_env(port):
    # The agent only talks plain HTTP to exactly localhost:8080 (NRMAAgentConfiguration.m), or to
    # any collector when the UITesting environment variable is set. Session replay and log uploads
    # ignore UITesting and still use HTTPS, so on other ports they fail against the stub.
    env = dict(os.environ)
    if port != 8080:
        env["SIMCTL_CHILD_UITesting"] = "1"
    return env


def launch_once(args, udid, bundle_id, container, collector, arm, round_index, warmup):
    run_id = uuid.uuid4().hex
    result_file = container / "Documents" / "nr-bench" / f"{run_id}.json"
    run(["xcrun", "simctl", "terminate", udid, bundle_id], check=False)
    time.sleep(args.cooldown)
    started = time.time()
    record = {"run_id": run_id, "arm": arm, "round": round_index, "warmup": warmup, "started": started}
    launch = run(["xcrun", "simctl", "launch", udid, bundle_id,
                  "-NRBenchArm", arm, "-NRBenchRunID", run_id,
                  "-NRBenchSettle", str(args.settle),
                  "-NRBenchCollectorPort", str(args.port)], check=False, env=launch_env(args.port))
    if launch.returncode != 0:
        record.update(status="launch_failed", detail=launch.stderr.strip()[-500:])
        return record
    deadline = started + args.settle + args.timeout
    while time.time() < deadline and not result_file.exists():
        time.sleep(0.25)
    run(["xcrun", "simctl", "terminate", udid, bundle_id], check=False)
    requests = [r for r in collector.requests_since(started) if r["token"].startswith("APP-TOKEN-BENCH")]
    record["collector_requests"] = len(requests)
    record["collector_connects"] = sum(r["path"].endswith("/connect") for r in requests)
    if not result_file.exists():
        record["status"] = "timeout"
        return record
    try:
        record["metrics"] = json.loads(result_file.read_text())
        record["status"] = "ok"
    except json.JSONDecodeError as e:
        record.update(status="bad_result", detail=str(e))
    result_file.unlink(missing_ok=True)
    return record


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--app", required=True, type=Path, help="Release NRTestApp.app built for the simulator")
    parser.add_argument("--device", default="booted", help="simulator UDID (default: the booted one)")
    parser.add_argument("--arms", default=",".join(ARMS), help="comma-separated arms (default: %(default)s)")
    parser.add_argument("--rounds", type=int, default=25)
    parser.add_argument("--warmup-rounds", type=int, default=2, help="discarded rounds run first")
    parser.add_argument("--settle", type=float, default=10, help="seconds after first frame before sampling")
    parser.add_argument("--cooldown", type=float, default=2, help="seconds between launches")
    parser.add_argument("--timeout", type=float, default=45, help="extra seconds to wait for a result")
    parser.add_argument("--seed", type=int, default=20261223)
    parser.add_argument("--port", type=int, default=8080,
                        help="stub collector port; only 8080 exercises session replay uploads (default: %(default)s)")
    parser.add_argument("--out", required=True, type=Path)
    parser.add_argument("--no-install", action="store_true", help="use the app already installed")
    args = parser.parse_args()

    arms = [a.strip() for a in args.arms.split(",") if a.strip()]
    unknown = set(arms) - set(ARMS)
    if unknown:
        sys.exit(f"unknown arms: {', '.join(sorted(unknown))}")
    app = args.app.resolve()
    if not (app / "Info.plist").exists():
        sys.exit(f"{app} is not an .app bundle")

    if port_in_use(args.port):
        sys.exit(f"port {args.port} is already in use (simulator apps share the host network); "
                 f"stop the listener (`lsof -nP -iTCP:{args.port} -sTCP:LISTEN`) or pass another --port")
    device = resolve_device(args.device)
    app_meta = app_metadata(app)
    bundle_id = app_meta["bundle_id"]
    if not args.no_install:
        run(["xcrun", "simctl", "install", device["udid"], str(app)])
    container = Path(run(["xcrun", "simctl", "get_app_container", device["udid"], bundle_id, "data"]).stdout.strip())

    args.out.mkdir(parents=True, exist_ok=True)
    meta = {
        "schema": 1,
        "kind": "simulator",
        "created": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "arms": arms,
        "rounds": args.rounds,
        "warmup_rounds": args.warmup_rounds,
        "settle_s": args.settle,
        "cooldown_s": args.cooldown,
        "seed": args.seed,
        "collector_port": args.port,
        "session_replay_uploads_reach_stub": args.port == 8080,
        "device": device,
        "app": app_meta,
        "git": git_revision(),
        "xcode": run(["xcodebuild", "-version"]).stdout.split("\n")[0],
        "host": {"machine": platform.machine(), "macos": platform.mac_ver()[0]},
    }
    (args.out / "meta.json").write_text(json.dumps(meta, indent=2) + "\n")

    collector = BenchCollector(args.port)
    collector.start()
    rng = random.Random(args.seed)
    total = (args.warmup_rounds + args.rounds) * len(arms)
    done = 0
    try:
        with open(args.out / "runs.jsonl", "w") as runs:
            for round_index in range(-args.warmup_rounds, args.rounds):
                order = arms[:]
                rng.shuffle(order)
                for arm in order:
                    record = launch_once(args, device["udid"], bundle_id, container, collector,
                                         arm, round_index, warmup=round_index < 0)
                    runs.write(json.dumps(record) + "\n")
                    runs.flush()
                    done += 1
                    m = record.get("metrics", {})
                    print(f"[{done}/{total}] round {round_index:>3} {arm:<8} {record['status']:<13}"
                          f" launch={m.get('launch_ms', float('nan')):7.1f}ms"
                          f" footprint={m.get('footprint_mib', float('nan')):6.1f}MiB"
                          f" cpu={m.get('cpu_settle_pct', float('nan')):5.2f}%"
                          f" connects={record.get('collector_connects', 0)}", flush=True)
    finally:
        collector.stop()
        run(["xcrun", "simctl", "terminate", device["udid"], bundle_id], check=False)
    print(f"wrote {args.out / 'runs.jsonl'}")


if __name__ == "__main__":
    main()
