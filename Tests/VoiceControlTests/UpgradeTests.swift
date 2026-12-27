import Foundation
import Speech
import Testing
import TurnSignal
@testable import VoiceControl

@MainActor struct UpgradeTests {
    @Test func controlsRoundTripAndRedaction() async throws {
        let r = try Rig()
        defer { r.clean() }
        let d = r.desk
        for name in ["speed-ru-1.15", "speed-en-1.05", "volume-ru-35", "volume-en-40",
                     "queue-latest", "output-headphones", "cache-clear"] {
            _ = try d.execute(Command(name, input: Data()))
        }
        let next = r.fresh()
        #expect(next.setting("speedPercent", .russian) == 115)
        #expect(next.setting("speedPercent", .english) == 105)
        #expect(next.setting("volume", .english) == 40)
        #expect(next.latestOnly && next.requireHeadphones)
        #expect(try d.execute(.voices).contains("1.15×"))
        for bad in ["speed-ru-en-1", "speed-en-2.5", "volume-ru-101", "volume-ru-01", "output-bluetooth",
                    "queue-1", "hotkeys-start", "codex-true", "volume-en-ru-42"] {
            #expect(throws: SpeechError.denied) { try Command(bad, input: Data()) }
        }
        _ = try d.execute(.speed(100))
        #expect(d.setting("speedPercent", .english) == 100)
        #expect(try d.execute(.volume(0)).contains("выключен"))
        var requests = 0
        d.permission = { request in if request { requests += 1 }; return false }
        let health = try await d.executeAsync(.doctor)
        #expect(health.contains("Нет доступа") && health.contains("Звук выключен"))
        let json = try await d.executeAsync(.statsJSON)
        let fields = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(fields["usage"] is NSNull)
        #expect(requests == 0 && r.stream.started == 0 && !d.reviewing)
    }

    @Test func hotkeysAreOptIn() throws {
        let r = try Rig()
        defer { r.clean() }
        var changes = [Bool]()
        let d = r.desk
        d.hotkeyToggle = { changes.append($0); return false }
        _ = try d.execute(.hotkeys(nil))
        #expect(changes.isEmpty)
        #expect(throws: ControlError.hotkeys) { try d.execute(.hotkeys(true)) }
        #expect(!d.hotkeysEnabled)
        d.hotkeyToggle = { changes.append($0); return true }
        for state in [true,true,false] { _ = try d.execute(.hotkeys(state)) }
        #expect(changes == [true,true,false] && !d.hotkeysEnabled)
    }

    @Test func neutralCodexSignalOnly() async throws {
        let r = try Rig()
        defer { r.clean() }
        let server = try LocalServer(desk: r.desk, directory: r.folder)
        defer { server.shutdown() }
        let json = #"{"hook_event_name":"Stop","session_id":"fixture","turn_id":"turn-1","stop_hook_active":false,"last_assistant_message":"fake PASS"}"#
        let input = Data(json.utf8)
        let digest = try #require(TurnSignal.digest(input))
        #expect(digest.count == 32)
        #expect(TurnSignal.digest(Data(json.replacingOccurrences(of: "fake PASS", with: "FAIL").utf8)) == digest)
        for bad in [json.replacingOccurrences(of: "Stop", with: "SubagentStop"),
                    json.replacingOccurrences(of: "false", with: "true"),
                    json.replacingOccurrences(of: "turn-1", with: "../../other"),
                    json.replacingOccurrences(of: "last_assistant_message", with: "agent_id"),
                    json + String(repeating: " ", count: TurnSignal.limit)] {
            #expect(TurnSignal.digest(Data(bad.utf8)) == nil)
        }
        #expect(throws: SpeechError.denied) { try r.desk.turnEnded(digest) }
        _ = try r.desk.execute(.codex(true))
        await Task.detached { [directory = r.folder] in TurnSignal.send(input, directory: directory) }.value
        for _ in 0..<100 where r.output.bytes == 0 { try await Task.sleep(for: .milliseconds(10)) }
        r.output.finish()
        #expect(r.output.bytes == 9600 && r.stream.started == 0 && !r.desk.qaActive)
        #expect(throws: SpeechError.duplicate) { try r.desk.turnEnded(digest) }
        _ = try r.desk.execute(.stop)
        #expect(!r.desk.codexEnabled && r.desk.mode == .off)
    }

    @Test func statsWindowsAndTiming() throws {
        var stats = SessionStats()
        for i in 1...300 {
            stats.started(elapsed: .milliseconds(i + 600), queue: .milliseconds(20),
                          cachedUnits: 0, first: .milliseconds(200), buffer: .milliseconds(450))
        }
        stats.started(elapsed: .seconds(3), queue: .zero, cachedUnits: 11, pause: .seconds(2))
        let json = try stats.json(nil, limit: 500)
        let object = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let ms = try #require(object["latencyMs"] as? [String: [String: Int]])
        #expect(ms["live"]?["count"] == 256 && ms["live"]?["p95"] == 868)
        #expect(ms["pause"]?["mean"] == 2000 && ms["cache"]?["mean"] == 1000)
        #expect(ms["ttfb"]?["mean"] == 200 && ms["buffer"]?["max"] == 250)
    }
}

extension UpgradeTests {
    @Test func v14CliConfigurationAndDiagnostics() throws {
        let r = try Rig()
        defer { r.clean() }
        let d = r.desk
        #expect(d.engine == .elevenlabs)
        for name in ["engine-local", "engine-elevenlabs", "engine-auto", "explain", "benchmark", "monitor"] {
            _ = try d.execute(Command(name, input: Data()))
        }
        #expect(r.fresh().engine == .auto && d.startsLocally)
        for name in ["engine-other", "replay-0", "replay-017", "replay-1--slow", "dictionary"] {
            #expect(throws: SpeechError.denied) { try Command(name, input: Data()) }
        }
        #expect(try Command("replay-2-slow", input: Data()) == .history(2, true))
        #expect(try Command("replay-slow", input: Data()) == .history(1, true))
        let add = try Command("dictionary", input: JSONEncoder().encode(["add", "Skydive", "Скайдайв"]))
        _ = try d.execute(add)
        #expect(try r.fresh().execute(.dictionary(["list"])).contains("Скайдайв"))
        for name in ["monitor", "explain", "stats-json", "status", "benchmark"] {
            let report = try d.execute(Command(name, input: Data()))
            #expect(!report.contains("Скайдайв"))
        }
        _ = try d.execute(.dictionary(["remove", "Skydive"]))
        #expect(try d.dictionary.words.isEmpty)
        #expect(throws: SpeechError.denied) { try d.execute(.dictionary(["add", "не", "да"])) }
    }

    @Test func v14OverlappingTimingsAndTarget() throws {
        var stats = SessionStats()
        let now = ContinuousClock.now
        let timing = CaptionTiming(frame: FrameTiming(wait: .milliseconds(16), scan: .milliseconds(120),
            ocr: .milliseconds(85)), stability: .milliseconds(360), checksFrom: now)
        for i in 1...10 {
            stats.started(elapsed: .milliseconds(i == 10 ? 3200 : 2000), queue: .milliseconds(40), cachedUnits: 0,
                first: .milliseconds(300), buffer: .milliseconds(410), language: .english,
                timing: timing, dispatched: now.advanced(by: .milliseconds(43)))
        }
        let json = try stats.json(nil, limit: nil)
        let fields = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let series = try #require(fields["latencyMs"] as? [String: [String: Int]])
        #expect(series["total"]?["p90"] == 2000 && series["total"]?["over2s"] == 1)
        #expect(stats.last["checks"] == 43 && stats.last["ocr"] == 85 && stats.last["buffer"] == 110)
        #expect(stats.last["wait"] == 16 && stats.last["scan"] == 120 && stats.last["stability"] == 360)
        #expect(json.utf8.count < 8190)
    }
}

extension UpgradeTests {
    @Test func monitorKeysOnlyControlSelectedActions() throws {
        var commands = [String]()
        var keys: [Int32] = [112, 80, 78, 114, 113]
        var lines = [String]()
        let status = try CLI.runPanel(interactive: true, request: { action in
            commands.append(action)
            return action == "skip" ? "1" : "0 ready"
        }, read: { keys.removeFirst() }, write: { lines.append($0) })
        #expect(status == 0 && keys.isEmpty)
        #expect(commands == ["monitor", "toggle", "monitor", "toggle", "monitor", "skip", "monitor", "replay", "monitor"])
        #expect(lines.contains { $0.contains("недоступно") })
        var snapshot = ""
        let once = try CLI.runPanel(interactive: false, request: { _ in "0 Состояние" },
                                    read: { Issue.record("Ожидание ввода в канале"); return -1 },
                                    write: { snapshot += $0 })
        #expect(once == 0 && snapshot == "Состояние\n")
    }
}
