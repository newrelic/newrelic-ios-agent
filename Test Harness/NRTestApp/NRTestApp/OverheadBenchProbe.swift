//
//  OverheadBenchProbe.swift
//  NRTestApp
//
//  Measures one cold launch for the agent overhead benchmark (scripts/overhead-bench).
//  Inactive unless the app is launched with `-NRBenchArm <arm> -NRBenchRunID <id>`:
//
//    off       the agent is linked but NewRelic.start is never called
//    agent     the agent starts against the bench stub collector, which disables session replay
//    agent_sr  the same, but the stub enables session replay at 100% sampling
//
//  `-NRBenchSettle <seconds>` (default 10) sets how long after the first frame to wait
//  before sampling memory and CPU. `-NRBenchCollectorPort <port>` (default 8080) is the
//  host port of the stub collector (bench_collector.py); see run_overhead_bench.py for why
//  only 8080 exercises session replay uploads. The result is written as JSON to
//  Documents/nr-bench/<run id>.json, which the runner reads from the app's data container.
//

import UIKit
import Darwin

enum OverheadBench {
    static let arms: Set<String> = ["off", "agent", "agent_sr"]

    /// The arm this launch belongs to, or nil when the app was not launched by the bench runner.
    static let arm: String? = {
        guard let arm = UserDefaults.standard.string(forKey: "NRBenchArm"), arms.contains(arm),
              runID != nil else { return nil }
        return arm
    }()
    static let runID: String? = UserDefaults.standard.string(forKey: "NRBenchRunID")
    static var startsAgent: Bool { arm != nil && arm != "off" }
    static var applicationToken: String { arm == "agent_sr" ? "APP-TOKEN-BENCH-SR" : "APP-TOKEN-BENCH-NOSR" }
    static var collectorAddress: String {
        let port = UserDefaults.standard.integer(forKey: "NRBenchCollectorPort")
        return "localhost:\(port > 0 ? port : 8080)"
    }

    private static var probe: Probe?

    /// Call first thing in application(_:didFinishLaunchingWithOptions:).
    static func launchBegan() {
        guard let arm, let runID else { return }
        let settle = UserDefaults.standard.double(forKey: "NRBenchSettle")
        probe = Probe(arm: arm, runID: runID, settleSeconds: settle > 0 ? settle : 10)
    }

    /// Call at the end of application(_:didFinishLaunchingWithOptions:), after NewRelic.start.
    static func launchConfigured() {
        probe?.didFinishLaunchingReturned()
    }

    private final class Probe: NSObject {
        let arm: String
        let runID: String
        let settleSeconds: Double
        let processStart: Double?
        let mainEntered = Probe.wallClock()
        var didFinishReturned: Double?
        var firstFrame: Double?
        var cpuAtFirstFrame: Double = 0
        var displayLink: CADisplayLink?

        init(arm: String, runID: String, settleSeconds: Double) {
            self.arm = arm
            self.runID = runID
            self.settleSeconds = settleSeconds
            self.processStart = Probe.processStartTime()
            super.init()
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
        }

        func didFinishLaunchingReturned() {
            didFinishReturned = Probe.wallClock()
        }

        /// The first display-link tick once a key window has its root view on screen.
        @objc private func tick(_ link: CADisplayLink) {
            let visible = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .contains { $0.isKeyWindow && $0.rootViewController?.view.window != nil }
            guard visible else { return }
            link.invalidate()
            displayLink = nil
            firstFrame = Probe.wallClock()
            cpuAtFirstFrame = Probe.processCPUSeconds()
            DispatchQueue.main.asyncAfter(deadline: .now() + settleSeconds) { [self] in
                finish()
            }
        }

        private func finish() {
            let end = Probe.wallClock()
            let cpuEnd = Probe.processCPUSeconds()
            let (footprint, footprintPeak) = Probe.physFootprint()
            var result: [String: Any] = [
                "schema": 1,
                "run_id": runID,
                "arm": arm,
                "agent_started": OverheadBench.startsAgent,
                "settle_s": settleSeconds,
                "cpu_launch_ms": cpuAtFirstFrame * 1000,
                "os": UIDevice.current.systemVersion,
                "model": Probe.hardwareModel(),
            ]
            if let firstFrame {
                // CPU time spent between the first frame and the sample, as a share of one core.
                result["cpu_settle_pct"] = (cpuEnd - cpuAtFirstFrame) / (end - firstFrame) * 100
                if let processStart {
                    result["launch_ms"] = (firstFrame - processStart) * 1000
                    result["premain_ms"] = (mainEntered - processStart) * 1000
                }
                if let didFinishReturned {
                    result["did_finish_ms"] = (didFinishReturned - mainEntered) * 1000
                }
            }
            if let footprint { result["footprint_mib"] = footprint }
            if let footprintPeak { result["footprint_peak_mib"] = footprintPeak }
            write(result)
        }

        private func write(_ result: [String: Any]) {
            let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("nr-bench", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
                // Atomic, so the runner never reads a partial file.
                try data.write(to: dir.appendingPathComponent("\(runID).json"), options: .atomic)
            } catch {
                print("[NRBench] failed to write result: \(error)")
            }
        }

        static func wallClock() -> Double {
            var tv = timeval()
            gettimeofday(&tv, nil)
            return Double(tv.tv_sec) + Double(tv.tv_usec) / 1_000_000
        }

        /// When the kernel created this process, on the same clock as wallClock().
        static func processStartTime() -> Double? {
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.stride
            var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
            guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return nil }
            let start = info.kp_proc.p_starttime
            return Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
        }

        static func processCPUSeconds() -> Double {
            var usage = rusage()
            getrusage(RUSAGE_SELF, &usage)
            func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
            return seconds(usage.ru_utime) + seconds(usage.ru_stime)
        }

        /// phys_footprint and its peak in MiB: the figure jetsam uses for memory limits.
        static func physFootprint() -> (Double?, Double?) {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                    task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
                }
            }
            guard kr == KERN_SUCCESS else { return (nil, nil) }
            let mib = 1024.0 * 1024.0
            return (Double(info.phys_footprint) / mib, Double(info.ledger_phys_footprint_peak) / mib)
        }

        static func hardwareModel() -> String {
            if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"] {
                return "\(simulated) (simulator)"
            }
            var size = 0
            sysctlbyname("hw.machine", nil, &size, nil, 0)
            var machine = [CChar](repeating: 0, count: size)
            sysctlbyname("hw.machine", &machine, &size, nil, 0)
            return String(cString: machine)
        }
    }
}
