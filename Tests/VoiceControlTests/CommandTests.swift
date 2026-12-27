import Foundation
import Testing
import Speech
@testable import VoiceControl

private let sample = #"{"version":1,"event":"qa_blocked","event_id":"synthetic-attempt-0042"}"#

struct CommandTests {
    @Test func cannotAssertSuccessFromCLI() throws {
        for event in ["qa_passed", "checks_passed", "implementation_done", "phase_complete"] {
            let forged = sample.replacingOccurrences(of: "qa_blocked", with: event)
            #expect(throws: SpeechError.denied) { try Command("notify", input: Data(forged.utf8)) }
        }
    }

    @Test func strictNotice() throws {
        let command = try Command("notify", input: Data(sample.utf8))
        #expect(command == .notify(.blocked, "synthetic-attempt-0042"))
        for invalid in [
            sample.replacingOccurrences(of: ":1,", with: ":2,"),
            sample.replacingOccurrences(of: ":1,", with: ":true,"),
            sample.replacingOccurrences(of: "qa_blocked", with: "untrusted"),
            sample.replacingOccurrences(of: "synthetic-attempt-0042", with: "../private"),
            sample.replacingOccurrences(of: "synthetic-attempt-0042", with: ""),
            sample.replacingOccurrences(of: "synthetic-attempt-0042", with: String(repeating: "a", count: 65)),
            sample.replacingOccurrences(of: "{", with: "{\"text\":\"hello\","),
            sample + String(repeating: " ", count: 512), "{}", "open"
        ] {
            #expect(throws: SpeechError.denied) { try Command("notify", input: Data(invalid.utf8)) }
        }
        #expect(throws: SpeechError.denied) { try Command("stop", input: Data(sample.utf8)) }
        #expect(throws: SpeechError.denied) { try Command("start", input: Data()) }
        #expect(throws: SpeechError.denied) { try Command(packet: Data("2 100 stop\n".utf8), now: 100) }
        let packet = Data("1 100 stop\n".utf8)
        #expect(try Command(packet: packet, now: 101) == .stop)
        #expect(throws: SpeechError.denied) { try Command(packet: packet, now: 99) }
        #expect(throws: SpeechError.denied) { try Command(packet: packet, now: 2_000_000_100) }
    }

    @MainActor @Test func localRoundTrip() async throws {
        let r = try Rig()
        defer { r.clean() }
        let directory = r.folder
        let server = try LocalServer(desk: r.desk, directory: directory)
        defer { server.shutdown() }
        #expect(throws: SpeechError.denied) { try LocalServer(desk: r.desk, directory: directory) }
        func call(_ name: String, _ text: String = "") async throws -> String {
            try await Task.detached { try CLI.call(name, input: Data(text.utf8), directory: directory) }.value
        }
        let off = try await call("status")
        #expect(off.contains("Выключено"))
        let engine = try await call("engine-local")
        #expect(engine.contains("local"))
        let changed = try await call("dictionary", #"["add","Skydive","Скайдайв"]"#)
        #expect(changed.hasPrefix("0 "))
        let panel = try await call("monitor")
        #expect(panel.contains("macOS") && !panel.contains("Скайдайв"))
        _ = try await call("engine-elevenlabs")
        r.desk.select(.harness)
        let usage = try await call("usage")
        #expect(usage.contains("Реальные запросы · 0"))
        let ok = try await call("notify", sample)
        #expect(ok.hasPrefix("0 "))
        let again = try await call("notify", sample)
        #expect(again.hasPrefix("1 "))
        r.output.finish()
        _ = try await call("test")
        _ = try await call("stop")
        #expect(r.desk.mode == .off && r.output.callbacks.isEmpty)
        #expect(r.stream.started == 0)
        server.shutdown()
        await #expect(throws: SpeechError.interrupted) { try await call("status") }
    }
}

extension CommandTests {
    @MainActor @Test func speedPauseAndLogin() throws {
        let r = try Rig()
        defer { r.clean() }
        let d = r.desk
        #expect(d.speed == 100)
        for (text, percent) in [("0.5",50),("1",100),("1.02",102),("2.00",200),("1.2",120)] {
            let cmd = try Command("speed-" + text, input: Data())
            #expect(cmd == .speed(percent))
            _ = try d.execute(cmd)
            #expect(d.speed == percent && r.fresh().speed == percent)
        }
        for name in ["speed-0.49", "speed-2.01", "speed-nan", "speed-1.", "speed-1,1", "speed-.9",
                     "speed-1.223", "speed-01", "speed-1e0", "speed-", "autostart", "autostart-yes"] {
            #expect(throws: SpeechError.denied) { try Command(name, input: Data()) }
        }
        for name in ["pause", "resume"] {
            let cmd = try Command(name, input: Data())
            #expect(throws: SpeechError.denied) { try d.execute(cmd) }
        }
        var changes = [Bool?]()
        d.loginItem = { changes.append($0); return "test" }
        for name in ["status", "on", "off"] {
            _ = try d.execute(Command("autostart-" + name, input: Data()))
        }
        #expect(changes == [nil, true, false])
        #expect(d.mode == .off && !d.automatic)
    }

    @Test func statsMeasureEpisodesInsteadOfFrames() {
        var stats = SessionStats()
        for ms in stride(from: 0, through: 2000, by: 40) { stats.observation(reject: true, at: .milliseconds(ms)) }
        stats.observation(reject: false, at: .seconds(3))
        stats.observation(reject: true, at: .seconds(4))
        stats.observation(reject: false, at: .milliseconds(4150))
        #expect(stats.rejected == 1)
        stats.started(elapsed: .seconds(2), queue: .milliseconds(800), cachedUnits: 0)
        stats.started(elapsed: .milliseconds(500), queue: .zero, cachedUnits: 8)
        let result = stats.summary.joined()
        #expect(result.contains("1250 мс") && result.contains("400 мс") && result.contains("1 из 2"))
        #expect(stats.saved == 8)
    }
}

extension CommandTests {
    @MainActor @Test func quitAcknowledgedBeforeTermination() async throws {
        let r = try Rig()
        defer { r.clean() }
        let directory = r.folder
        let server = try LocalServer(desk: r.desk, directory: directory)
        defer { server.shutdown() }
        var calls = 0
        r.desk.quit = { calls += 1 }
        let response = try await Task.detached { try CLI.call("quit", directory: directory) }.value
        #expect(response.hasPrefix("0 ") && calls == 1)
        #expect(throws: SpeechError.interrupted) { try CLI.call("status", directory: directory) }
    }
}
