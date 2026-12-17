// Swoop qualification probe. Compiled by scripts/qualify-macos.sh with swiftc.
//
//   probe launch <executable> [--ready-timeout S] [--footprint-at S] [--cpu-window S]
//   probe stats                       numbers on stdin, one per line
//   probe displays                    display count and backing scales
//
// `launch` spawns the executable as its own child, measures launch-to-ready
// proxies, optionally samples idle footprint and CPU, then sends SIGTERM to that
// child only. It never touches other processes, never reads window titles or
// pixels, posts no input and needs no permission. Output is one line of
// key=value pairs; times are milliseconds, memory is bytes.
//
// SPDX-License-Identifier: AGPL-3.0-only

import AppKit
import Darwin

setvbuf(stdout, nil, _IOLBF, 0)

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("probe: \(message)\n".utf8))
    exit(2)
}

func nowNs() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
func ms(_ ns: UInt64) -> String { String(format: "%.2f", Double(ns) / 1e6) }

private let timebase: (UInt64, UInt64) = {
    var info = mach_timebase_info_data_t()
    mach_timebase_info(&info)
    return (UInt64(info.numer), UInt64(info.denom))
}()

struct Usage {
    var cpuNs: UInt64
    var footprint: UInt64
    var wakeups: UInt64
    var wallNs: UInt64
}

/// Reads the child's resource usage. CPU times are reported in Mach ticks.
func usage(_ pid: pid_t) -> Usage? {
    var info = rusage_info_v4()
    let status = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    guard status == 0 else { return nil }
    let ticks = info.ri_user_time + info.ri_system_time
    return Usage(
        cpuNs: ticks * timebase.0 / timebase.1,
        footprint: info.ri_phys_footprint,
        wakeups: info.ri_pkg_idle_wkups + info.ri_interrupt_wkups,
        wallNs: nowNs()
    )
}

/// Window numbers on the status-bar layer. Only numbers and layers are read:
/// no titles, owners' names or pixels, so no Screen Recording access is needed.
/// On macOS 26 Control Center owns every status item window, so attribution is
/// by difference around the spawn and confirmed by removal after exit.
func statusWindows() -> Set<UInt32> {
    let level = Int(CGWindowLevelForKey(.statusWindow))
    let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
    var result = Set<UInt32>()
    for window in list where (window[kCGWindowLayer as String] as? Int) == level {
        if let number = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value { result.insert(number) }
    }
    return result
}

func reap(_ pid: pid_t, timeoutNs: UInt64) -> Int32? {
    let deadline = nowNs() + timeoutNs
    var status: Int32 = 0
    while nowNs() < deadline {
        let result = waitpid(pid, &status, WNOHANG)
        if result == pid { return status }
        if result < 0 { return nil }
        usleep(2000)
    }
    return nil
}

func sleepUntil(_ deadline: UInt64) {
    while true {
        let now = nowNs()
        if now >= deadline { return }
        let remaining = deadline - now
        usleep(UInt32(min(remaining / 1000, 500_000)))
    }
}

func launch(_ arguments: [String]) {
    guard let executable = arguments.first else { fail("launch needs an executable") }
    var readyTimeout = 10.0, footprintAt = 0.0, cpuWindow = 0.0
    var index = 1
    while index < arguments.count {
        guard index + 1 < arguments.count, let value = Double(arguments[index + 1]), value >= 0 else {
            fail("invalid option \(arguments[index])")
        }
        switch arguments[index] {
        case "--ready-timeout": readyTimeout = value
        case "--footprint-at": footprintAt = value
        case "--cpu-window": cpuWindow = value
        default: fail("unknown option \(arguments[index])")
        }
        index += 2
    }
    guard FileManager.default.isExecutableFile(atPath: executable) else { fail("not executable: \(executable)") }

    var fields: [(String, String)] = []
    func emit() { print(fields.map { "\($0.0)=\($0.1)" }.joined(separator: " ")) }

    let before = statusWindows()
    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    defer { posix_spawn_file_actions_destroy(&actions) }
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
    posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
    let argv: [UnsafeMutablePointer<CChar>?] = [strdup(executable), nil]
    defer { argv.forEach { free($0) } }

    var pid: pid_t = 0
    let start = nowNs()
    let spawned = posix_spawn(&pid, executable, &actions, nil, argv, environ)
    guard spawned == 0 else { fail("posix_spawn failed: \(String(cString: strerror(spawned)))") }

    var finishedNs: UInt64?, statusNs: UInt64?
    var ours = Set<UInt32>()
    var exitedEarly = false
    let readyDeadline = start + UInt64(readyTimeout * 1e9)
    while nowNs() < readyDeadline {
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) == pid { exitedEarly = true; break }
        if finishedNs == nil, NSRunningApplication(processIdentifier: pid)?.isFinishedLaunching == true {
            finishedNs = nowNs() - start
        }
        if statusNs == nil {
            let added = statusWindows().subtracting(before)
            if !added.isEmpty { statusNs = nowNs() - start; ours = added }
        }
        if finishedNs != nil, statusNs != nil { break }
        usleep(500)
    }
    fields.append(("finished_launching_ms", finishedNs.map(ms) ?? "none"))
    fields.append(("status_item_ms", statusNs.map(ms) ?? "none"))
    if exitedEarly {
        fields.append(("result", "exited-early"))
        emit()
        exit(1)
    }

    if footprintAt > 0 {
        sleepUntil(start + UInt64(footprintAt * 1e9))
        guard let first = usage(pid) else { fail("cannot read usage of child") }
        fields.append(("footprint_bytes", String(first.footprint)))
        if cpuWindow > 0 {
            sleepUntil(first.wallNs + UInt64(cpuWindow * 1e9))
            guard let second = usage(pid) else { fail("cannot read usage of child") }
            let wall = Double(second.wallNs - first.wallNs)
            fields.append(("cpu_window_s", String(format: "%.1f", wall / 1e9)))
            fields.append(("cpu_ms", ms(second.cpuNs - first.cpuNs)))
            fields.append(("cpu_percent", String(format: "%.4f", Double(second.cpuNs - first.cpuNs) / wall * 100)))
            fields.append(("wakeups_per_s", String(format: "%.2f", Double(second.wakeups - first.wakeups) / (wall / 1e9))))
            fields.append(("footprint_end_bytes", String(second.footprint)))
        }
    }

    // Teardown: graceful termination of our own child, then confirm its
    // status item went away (which also confirms attribution).
    let termStart = nowNs()
    kill(pid, SIGTERM)
    var teardown = "clean"
    if let status = reap(pid, timeoutNs: 5_000_000_000) {
        fields.append(("exit_ms", ms(nowNs() - termStart)))
        if !(status & 0x7f == SIGTERM || (status & 0x7f == 0 && (status >> 8) & 0xff == 0)) { teardown = "unexpected-status-\(status)" }
    } else {
        kill(pid, SIGKILL) // our own child only, after it ignored SIGTERM for 5 s
        _ = reap(pid, timeoutNs: 2_000_000_000)
        teardown = "sigterm-timeout"
    }
    var attributed = ours.isEmpty ? "no-status-item" : "pending"
    let goneDeadline = nowNs() + 3_000_000_000
    while attributed == "pending" {
        if statusWindows().isDisjoint(with: ours) { attributed = "yes" } else if nowNs() > goneDeadline { attributed = "no" }
        else { usleep(5000) }
    }
    fields.append(("status_item_attributed", attributed))
    fields.append(("teardown", teardown))
    fields.append(("result", teardown == "clean" && statusNs != nil && attributed == "yes" ? "ok" : "check"))
    emit()
}

func stats() {
    var values: [Double] = []
    while let line = readLine() {
        let text = line.trimmingCharacters(in: .whitespaces)
        if text.isEmpty { continue }
        guard let value = Double(text) else { fail("not a number: \(text)") }
        values.append(value)
    }
    guard !values.isEmpty else { print("n=0"); return }
    values.sort()
    func rank(_ p: Double) -> Double { values[max(0, Int((p * Double(values.count)).rounded(.up)) - 1)] }
    let mean = values.reduce(0, +) / Double(values.count)
    print(String(format: "n=%d min=%.4g median=%.4g p95=%.4g max=%.4g mean=%.4g",
                 values.count, values[0], rank(0.5), rank(0.95), values[values.count - 1], mean))
}

func displays() {
    let screens = NSScreen.screens
    let scales = screens.map { String(format: "%.1f", $0.backingScaleFactor) }.joined(separator: ",")
    let sizes = screens.map { "\(Int($0.frame.width))x\(Int($0.frame.height))" }.joined(separator: ",")
    print("displays=\(screens.count) scales=\(scales.isEmpty ? "none" : scales) points=\(sizes.isEmpty ? "none" : sizes)")
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "launch": launch(Array(arguments.dropFirst()))
case "stats": stats()
case "displays": displays()
default: fail("usage: probe launch <executable> [options] | probe stats | probe displays")
}
