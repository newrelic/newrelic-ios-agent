# Agent overhead bench

Measures what the agent costs NRTestApp at launch and while idle, with and without session replay,
and gates the result as PASS, BLOCK or GATED.

| File | Role |
|---|---|
| `Test Harness/NRTestApp/NRTestApp/OverheadBenchProbe.swift` | In-app probe; defines the arms and what each launch measures |
| `bench_collector.py` | Stub collector the agent arms connect to |
| `run_overhead_bench.py` | Installs the app and runs shuffled rounds of cold launches |
| `evaluate_overhead.py` | Paired comparison, bootstrap intervals, limits and exit codes |
| `test_evaluate_overhead.py` | Decision-logic tests on synthetic runs |

## Run it

Use a simulator nothing else is driving: each launch takes the foreground, and other workloads on the
host add noise.

```bash
xcodebuild -workspace Agent.xcworkspace -scheme NRTestApp -configuration Release \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath /tmp/nrbench-dd build

python3 scripts/overhead-bench/run_overhead_bench.py \
  --app /tmp/nrbench-dd/Build/Products/Release-iphonesimulator/NRTestApp.app \
  --device <simulator UDID> --rounds 25 --out .bench/run-1

python3 scripts/overhead-bench/evaluate_overhead.py .bench/run-1 --markdown .bench/run-1/report.md
```

Run the default port, 8080, whenever it is free: it is the only port where session replay uploads reach
the stub (see `launch_env` in the runner). A 25-round run with the default 10 s settle takes about 20
minutes.

To set your own limits, pass `--config` with a JSON object overriding keys of `DEFAULT_CONFIG` in
`evaluate_overhead.py`.

## Limits of the prototype

- **Simulator only.** Timings depend on the host Mac, so compare arms within one run, not across
  machines. Physical-device numbers need a real-device runner (LambdaTest or `devicectl`).
- **`off` links the agent.** It skips `NewRelic.start`, so anything the agent does at load time is in
  the baseline, and binary size goes unmeasured. Measuring those needs an NRTestApp build without the
  agent.
- **Launch and idle only.** The workload is a cold launch plus a quiet settle window. Scrolling and
  navigation workloads would come from the existing Appium tests.
- **Starting limits** come from Caliper APM's published SDK overhead bar, pending a team decision.
