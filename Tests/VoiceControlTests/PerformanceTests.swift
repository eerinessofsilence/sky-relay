import Darwin
import Foundation
import Testing
import Speech
@testable import VoiceControl

/// Измерять по одному процессу. Общая нагрузка параллельных тестов искажает CPU и память.
private struct Reading {
    let instant: ContinuousClock.Instant
    let cpu: Double
    let megabytes: Double

    init() throws {
        instant = .now
        var usage = rusage()
        guard getrusage(RUSAGE_SELF, &usage) == 0 else { throw MeasurementError.unavailable }
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1e6 }
        cpu = seconds(usage.ru_utime) + seconds(usage.ru_stime)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: info) / MemoryLayout<integer_t>.stride)
        let capacity = Int(count)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: capacity) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS, info.phys_footprint > 0 else { throw MeasurementError.unavailable }
        megabytes = Double(info.phys_footprint) / 1e6
    }

    func report(_ name: String, peak: Double) throws {
        let end = try Reading()
        let elapsed = instant.duration(to: end.instant) / .seconds(1)
        let percent = (end.cpu - cpu) * 100 / elapsed
        print(String(format: "S5 %@ seconds=%.3f cpu=%.3f%% MB=%.2f..%.2f end=%.2f",
                     name, elapsed, percent, megabytes, max(peak, megabytes, end.megabytes), end.megabytes))
    }
}

private enum MeasurementError: Error { case unavailable, noBuffer }

@MainActor private final class Meter: Player {
    var first: ContinuousClock.Instant?
    var queued = 0
    var total = 0
    func schedule(_ pcm: Data, played: @escaping @MainActor @Sendable () -> Void) {
        if first == nil { first = .now }
        queued += 1
        total += 1
    }
    func stop() { queued = 0; first = nil }
}

@MainActor struct PerformanceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["S5_PROFILE"] == "1"))
    func localProfile() async throws {
        let rig = try Rig()
        defer { rig.clean() }
        let meter = Meter()
        let desk = VoiceDesk(ledger: rig.ledger, defaults: rig.settings, player: meter,
                             stream: rig.stream, automated: false,
                             now: { .seconds(ProcessInfo.processInfo.systemUptime) })
        defer { desk.stop() }
        func measure(_ name: String, _ times: [Double]) {
            let ordered = times.sorted()
            let index = Int(ceil(Double(times.count) * 0.95)) - 1
            print(String(format: "S5 %@ n=%d p95_ms=%.4f max_ms=%.4f", name, times.count,
                         ordered[index], ordered[times.count - 1]))
        }
        func stop() -> Double {
            let start = ContinuousClock.now
            desk.stop()
            let elapsed = start.duration(to: .now) / .milliseconds(1)
            #expect(meter.queued == 0 && !desk.reading && !desk.busy && !desk.canReplay)
            return elapsed
        }
        func idle(_ mode: Mode) async throws {
            let initial = rig.stream.started
            desk.select(mode)
            #expect(desk.mode == mode)
            try await Task.sleep(for: .milliseconds(500))
            let baseline = try Reading()
            var peak = baseline.megabytes
            for _ in 0..<5 {
                try await Task.sleep(for: .seconds(1))
                peak = max(peak, try Reading().megabytes)
            }
            try baseline.report(mode.rawValue, peak: peak)
            #expect(!desk.reading && meter.queued == 0 && rig.stream.started == initial)
        }
        try await idle(.off)
        for mode in [Mode.quiet, .harness] {
            try await idle(mode)
            var first = [Double](), stopping = [Double]()
            let baseline = try Reading()
            var peak = baseline.megabytes
            for i in 0...150 {
                desk.select(mode)
                let id = UUID().uuidString
                let start = ContinuousClock.now
                try desk.deliver(.blocked, id: id)
                let scheduled = try #require(meter.first)
                let delay = start.duration(to: scheduled) / .milliseconds(1)
                let latency = stop()
                if i > 0 { first.append(delay); stopping.append(latency) }
                peak = max(peak, try Reading().megabytes)
            }
            try baseline.report("burst-" + mode.rawValue, peak: peak)
            measure(mode.rawValue, first)
            measure("stop-" + mode.rawValue, stopping)
            #expect(rig.stream.started == 0)
        }
        for mode in [Mode.sample, .conversation] {
            var first = [Double](), stopping = [Double](), reads = [Double]()
            var baseline: Reading?
            var peak = 0.0
            let initial = rig.stream.started
            for i in 0...20 {
                if i == 1 { baseline = try Reading() }
                desk.select(mode)
                try #require(desk.mode == mode)
                let start = ContinuousClock.now
                await desk.step()
                let read = start.duration(to: .now) / .milliseconds(1)
                if i > 0 { peak = max(peak, try Reading().megabytes) }
                if mode == .conversation {
                    while desk.reading && desk.recognition != .accepted && start.duration(to: .now) < .seconds(4) {
                        try await Task.sleep(for: .milliseconds(250))
                        await desk.step()
                    }
                    try #require(desk.recognition == .accepted, "Режим \(desk.mode), причина \(String(describing: desk.reason))")
                }
                while meter.first == nil && start.duration(to: .now) < .seconds(5) {
                    try await Task.sleep(for: .milliseconds(1))
                }
                guard let scheduled = meter.first else { throw MeasurementError.noBuffer }
                let delay = start.duration(to: scheduled) / .milliseconds(1)
                let latency = stop()
                if i > 0 {
                    first.append(delay)
                    stopping.append(latency)
                    reads.append(read)
                    peak = max(peak, try Reading().megabytes)
                } else {
                    print(String(format: "S5 warmup %@ first_ms=%.3f", mode.rawValue, delay))
                }
            }
            let recording = try #require(baseline)
            try recording.report(mode.rawValue, peak: peak)
            measure(mode.rawValue, first)
            if mode == .conversation { measure("render+first-read", reads) }
            measure("stop-" + mode.rawValue, stopping)
            #expect(rig.stream.started - initial == 21)
        }
        let total = meter.total
        try await Task.sleep(for: .milliseconds(500))
        #expect(meter.total == total && meter.queued == 0 && desk.mode == .off)
        print(String(format: "S5 released_MB=%.2f simulated=%d", try Reading().megabytes, rig.stream.started))
        try await idle(.off)
    }
}
