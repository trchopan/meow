import AppKit
import Combine
import Darwin
import Foundation
import SwiftUI
import XCTest
@testable import MeowApp

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Int = 0

    func increment() {
        lock.lock()
        _value += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }
}

private struct ProcessVitals {
    let physFootprintMB: Double
    let machPorts: Int
    let openFDs: Int
    let cpuSecs: Double

    static func capture() -> ProcessVitals {
        ProcessVitals(
            physFootprintMB: currentPhysFootprintMB(),
            machPorts: currentMachPortCount(),
            openFDs: currentOpenFDCount(),
            cpuSecs: currentProcessCpuSecs()
        )
    }

    private static func currentPhysFootprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride
        )
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0.0 }
        return Double(info.phys_footprint) / (1024.0 * 1024.0)
    }

    private static func currentMachPortCount() -> Int {
        var names: mach_port_name_array_t?
        var namesCount: mach_msg_type_number_t = 0
        var types: mach_port_type_array_t?
        var typesCount: mach_msg_type_number_t = 0

        let kr = mach_port_names(
            mach_task_self_,
            &names,
            &namesCount,
            &types,
            &typesCount
        )
        guard kr == KERN_SUCCESS else { return 0 }

        if let names {
            let size = vm_size_t(Int(namesCount) * MemoryLayout<mach_port_name_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: names), size)
        }
        if let types {
            let size = vm_size_t(Int(typesCount) * MemoryLayout<mach_port_type_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: types), size)
        }
        return Int(namesCount)
    }

    private static func currentOpenFDCount() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0
    }

    private static func currentProcessCpuSecs() -> Double {
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { return 0.0 }
        let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000.0
        let sys = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000.0
        return user + sys
    }
}

final class SoakTests: XCTestCase {
    private var shouldRunSoak: Bool {
        ProcessInfo.processInfo.environment["MEOW_RUN_SOAK"] == "1"
    }

    private var shouldAssertSLOs: Bool {
        ProcessInfo.processInfo.environment["MEOW_SOAK_ASSERT"] == "1"
    }

    private func writeSectionToOutputJSON(section: String, metrics: [String: Any]) {
        guard let outPath = ProcessInfo.processInfo.environment["MEOW_SOAK_OUT_JSON"],
              !outPath.isEmpty else {
            return
        }
        let url = URL(fileURLWithPath: outPath)
        var root: [String: Any] = [:]
        if let existing = try? Data(contentsOf: url),
           let decoded = try? JSONSerialization.jsonObject(with: existing) as? [String: Any] {
            root = decoded
        }
        root[section] = metrics
        if let data = try? JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys]
        ) {
            try? data.write(to: url)
        }
    }

    private func percentile(_ sortedValues: [Double], _ pct: Double) -> Double {
        guard !sortedValues.isEmpty else { return 0.0 }
        let idx = Double(sortedValues.count - 1) * (pct / 100.0)
        let lo = Int(floor(idx))
        let hi = Int(ceil(idx))
        if lo == hi { return sortedValues[lo] }
        let frac = idx - Double(lo)
        return sortedValues[lo] * (1.0 - frac) + sortedValues[hi] * frac
    }

    @MainActor
    func testSustainedAppLifecycleSoak() throws {
        try XCTSkipUnless(
            shouldRunSoak,
            "Set MEOW_RUN_SOAK=1 to run accelerated MeowApp lifecycle soak tests."
        )

        let ticks = Int(ProcessInfo.processInfo.environment["MEOW_SOAK_TICKS"] ?? "") ?? 3000

        // Isolate MEOW_STATE_DIR so soak never touches user's live ~/.local/share/meow
        let tempStateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("meow-swift-soak-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempStateDir, withIntermediateDirectories: true)
        let prevStateDir = getenv("MEOW_STATE_DIR").map { String(cString: $0) }
        setenv("MEOW_STATE_DIR", tempStateDir.path, 1)
        defer {
            if let prevStateDir {
                setenv("MEOW_STATE_DIR", prevStateDir, 1)
            } else {
                unsetenv("MEOW_STATE_DIR")
            }
            try? FileManager.default.removeItem(at: tempStateDir)
        }

        let appState = AppState()
        defer { appState.shutdownAllOnTerminate() }
        appState.selectMode(.attach)

        // Mount both primary SwiftUI views just like a long-lived Meow.app session
        let popoverHost = NSHostingController(rootView: PopoverView(appState: appState))
        let configHost = NSHostingController(rootView: ConfigWindowView(appState: appState))
        popoverHost.view.frame = NSRect(x: 0, y: 0, width: 320, height: 340)
        configHost.view.frame = NSRect(x: 0, y: 0, width: 500, height: 450)
        popoverHost.view.layoutSubtreeIfNeeded()
        configHost.view.layoutSubtreeIfNeeded()

        var notificationCount = 0
        let cancellable = appState.objectWillChange.sink { _ in
            notificationCount += 1
        }
        defer { cancellable.cancel() }

        // Warmup a few ticks before taking baseline vitals
        for _ in 0..<25 {
            appState.refreshAll()
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        notificationCount = 0

        let startVitals = ProcessVitals.capture()
        var latenciesMs: [Double] = []
        latenciesMs.reserveCapacity(ticks)

        let wallStart = CFAbsoluteTimeGetCurrent()
        for idx in 0..<ticks {
            let t0 = CFAbsoluteTimeGetCurrent()
            appState.refreshAll()
            let elapsedMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            latenciesMs.append(elapsedMs)

            if idx % 25 == 24 {
                popoverHost.view.layoutSubtreeIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.001))
            }
        }
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        let wallSecs = CFAbsoluteTimeGetCurrent() - wallStart
        let endVitals = ProcessVitals.capture()

        latenciesMs.sort()
        let p50 = percentile(latenciesMs, 50.0)
        let p95 = percentile(latenciesMs, 95.0)
        let p99 = percentile(latenciesMs, 99.0)
        let maxMs = latenciesMs.last ?? 0.0
        let notifsPerTick = ticks > 0 ? Double(notificationCount) / Double(ticks) : 0.0
        let memDeltaMB = endVitals.physFootprintMB - startVitals.physFootprintMB
        let portsDelta = endVitals.machPorts - startVitals.machPorts
        let fdsDelta = endVitals.openFDs - startVitals.openFDs
        let cpuDelta = endVitals.cpuSecs - startVitals.cpuSecs

        let metrics: [String: Any] = [
            "ticks": ticks,
            "wall_secs": (wallSecs * 1000.0).rounded() / 1000.0,
            "cpu_secs": (cpuDelta * 1000.0).rounded() / 1000.0,
            "refresh_latency_ms_p50": (p50 * 1000.0).rounded() / 1000.0,
            "refresh_latency_ms_p95": (p95 * 1000.0).rounded() / 1000.0,
            "refresh_latency_ms_p99": (p99 * 1000.0).rounded() / 1000.0,
            "refresh_latency_ms_max": (maxMs * 1000.0).rounded() / 1000.0,
            "state_change_notifications": notificationCount,
            "notifications_per_tick": (notifsPerTick * 1000.0).rounded() / 1000.0,
            "phys_footprint_start_mb": (startVitals.physFootprintMB * 100.0).rounded() / 100.0,
            "phys_footprint_end_mb": (endVitals.physFootprintMB * 100.0).rounded() / 100.0,
            "phys_footprint_delta_mb": (memDeltaMB * 100.0).rounded() / 100.0,
            "mach_ports_delta": portsDelta,
            "open_fds_delta": fdsDelta,
        ]
        writeSectionToOutputJSON(section: "sustained_lifecycle", metrics: metrics)

        print(
            "[swift-soak] sustained_lifecycle ticks=\(ticks) wall=\(String(format: "%.2f", wallSecs))s "
                + "notifs=\(notificationCount) (\(String(format: "%.2f", notifsPerTick))/tick) "
                + "p95=\(String(format: "%.3f", p95))ms p99=\(String(format: "%.3f", p99))ms "
                + "mem_delta=\(String(format: "%+.2f", memDeltaMB))MB ports_delta=\(portsDelta) fds_delta=\(fdsDelta)"
        )

        if shouldAssertSLOs {
            XCTAssertLessThanOrEqual(notifsPerTick, 0.1, "Excessive idle objectWillChange notifications")
            XCTAssertLessThanOrEqual(p99, 20.0, "High p99 refreshAll() latency on MainActor")
            XCTAssertLessThanOrEqual(memDeltaMB, 10.0, "Unexpected memory footprint growth during lifecycle soak")
            XCTAssertLessThanOrEqual(portsDelta, 100, "Unexpected Mach port growth during lifecycle soak")
            XCTAssertLessThanOrEqual(fdsDelta, 20, "Unexpected open FD growth during lifecycle soak")
        }
    }

    func testChildProcessLifecycleChurnSoak() throws {
        try XCTSkipUnless(
            shouldRunSoak,
            "Set MEOW_RUN_SOAK=1 to run accelerated ProcessController lifecycle soak tests."
        )

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("meow-proc-soak-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let burstScript = tempDir.appendingPathComponent("stub_burst.sh")
        try """
        #!/bin/sh
        i=0
        while [ "$i" -lt 250 ]; do
            echo "soak stdout line $i"
            i=$((i + 1))
        done
        echo "soak stderr summary" >&2
        """.write(to: burstScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: burstScript.path)

        let eofScript = tempDir.appendingPathComponent("stub_early_eof.sh")
        try """
        #!/bin/sh
        echo "starting early-eof child"
        exec 1>&- 2>&-
        sleep 1.5
        """.write(to: eofScript, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: eofScript.path)

        let prevMeowBin = getenv("MEOW_BIN").map { String(cString: $0) }
        defer {
            if let prevMeowBin {
                setenv("MEOW_BIN", prevMeowBin, 1)
            } else {
                unsetenv("MEOW_BIN")
            }
        }

        let controller = ProcessController()
        let lineCounter = LockedCounter()
        let exitCounter = LockedCounter()

        let startVitals = ProcessVitals.capture()

        // Part A: Repeated child start -> log burst -> clean exit cycles
        setenv("MEOW_BIN", burstScript.path, 1)
        let cycles = 10
        let burstStart = CFAbsoluteTimeGetCurrent()
        for _ in 0..<cycles {
            let exited = expectation(description: "burst child exited")
            controller.onLogLine = { _ in
                lineCounter.increment()
            }
            controller.onProcessExit = { _ in
                exitCounter.increment()
                exited.fulfill()
            }
            try controller.startLongRunning(arguments: ["attach"])
            wait(for: [exited], timeout: 10.0)
        }
        let burstWallSecs = CFAbsoluteTimeGetCurrent() - burstStart

        // Part B: Child closes stdout/stderr early before exiting (observe CPU usage)
        setenv("MEOW_BIN", eofScript.path, 1)
        let eofExited = expectation(description: "early-eof child exited")
        controller.onLogLine = { _ in }
        controller.onProcessExit = { _ in
            eofExited.fulfill()
        }
        let eofStartVitals = ProcessVitals.capture()
        try controller.startLongRunning(arguments: ["attach"])
        wait(for: [eofExited], timeout: 10.0)
        let eofEndVitals = ProcessVitals.capture()
        let eofCpuSecs = eofEndVitals.cpuSecs - eofStartVitals.cpuSecs

        let endVitals = ProcessVitals.capture()
        let memDeltaMB = endVitals.physFootprintMB - startVitals.physFootprintMB
        let fdsDelta = endVitals.openFDs - startVitals.openFDs
        let portsDelta = endVitals.machPorts - startVitals.machPorts
        let totalLinesReceived = lineCounter.value
        let exitCount = exitCounter.value

        let metrics: [String: Any] = [
            "burst_cycles": cycles,
            "total_lines_received": totalLinesReceived,
            "clean_exits": exitCount,
            "burst_wall_secs": (burstWallSecs * 1000.0).rounded() / 1000.0,
            "eof_window_cpu_secs": (eofCpuSecs * 1000.0).rounded() / 1000.0,
            "phys_footprint_delta_mb": (memDeltaMB * 100.0).rounded() / 100.0,
            "open_fds_delta": fdsDelta,
            "mach_ports_delta": portsDelta,
        ]
        writeSectionToOutputJSON(section: "process_churn", metrics: metrics)

        print(
            "[swift-soak] process_churn cycles=\(cycles) lines=\(totalLinesReceived) exits=\(exitCount) "
                + "eof_cpu=\(String(format: "%.3f", eofCpuSecs))s "
                + "mem_delta=\(String(format: "%+.2f", memDeltaMB))MB fds_delta=\(fdsDelta)"
        )

        XCTAssertEqual(exitCount, cycles, "Every child process cycle should report exit")
        XCTAssertGreaterThan(totalLinesReceived, 0, "Should capture child output lines")
        if shouldAssertSLOs {
            XCTAssertLessThanOrEqual(eofCpuSecs, 0.5, "Elevated CPU usage while child pipes are at EOF")
            XCTAssertLessThanOrEqual(fdsDelta, 10, "Open FD leak across child process cycles")
        }
    }
}
