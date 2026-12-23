import Foundation
import Testing
import Speech
import Harness
@testable import VoiceControl

/// Локальный приёмник использует тот же каталог и плеер S2/S3, что и меню.
@MainActor struct AdapterPlaybackTests {
    private let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("integration/fixtures")

    private func file(_ name: String) throws -> Data {
        try Data(contentsOf: directory.appendingPathComponent(name + ".json"))
    }

    @Test(arguments: ["skydive", "native"])
    func savedFinishToAudio(executor: String) throws {
        let r = try Rig()
        defer { r.clean() }
        let attempts = try JSONDecoder().decode([String: Attempt].self, from: file("attempts"))
        let expected = try #require(attempts[executor])
        let gate = try JSONDecoder().decode(Admission.self, from: file(executor == "native" ? "native-admission" : "admission"))
        let input = try file(executor + "-pass")
        r.desk.select(.harness)
        let adapter = EventAdapter(deliver: r.desk.accept)
        #expect(adapter.finished(input, expected: expected, admission: gate) == .success(.passed))
        r.output.finish()
        #expect(r.output.bytes == 14400)
        #expect(adapter.finished(input, expected: expected, admission: gate) == .failure(.duplicate))
        let replacement = EventAdapter(deliver: r.desk.accept)
        #expect(replacement.finished(input, expected: expected, admission: gate) == .failure(.unavailable))
        #expect(r.output.bytes == 14400 && r.stream.started == 0 && r.desk.frames == 0)
        r.desk.setQA(true)
        _ = try r.desk.execute(.stop)
        #expect(r.desk.qaActive && !r.desk.busy)
        #expect(try file(executor + "-pass") == input)
    }

    @Test func noRecoveryOrPaidFallback() throws {
        let attempts = try JSONDecoder().decode([String: Attempt].self, from: file("attempts"))
        let expected = try #require(attempts["skydive"])
        let gate = try JSONDecoder().decode(Admission.self, from: file("admission"))
        let input = try file("skydive-pass")
        for scenario in ["off", "missing", "busy", "unavailable", "conversation"] {
            let r = try Rig()
            defer { r.clean() }
            switch scenario {
            case "missing":
                r.desk.makeLibrary = { _ in throw SpeechError.missingPhrase }
                r.desk.select(.harness)
                #expect(r.desk.reason == .library)
            case "busy":
                r.desk.select(.harness)
                try r.desk.testSound()
                #expect(r.desk.busy)
            case "unavailable":
                r.desk.select(.harness)
                r.output.broken = true
            case "conversation": r.desk.select(.conversation)
            default: break
            }
            let before = r.output.bytes
            let adapter = EventAdapter(deliver: r.desk.accept)
            #expect(adapter.finished(input, expected: expected, admission: gate) == .failure(.unavailable))
            r.output.broken = false
            r.desk.select(.harness)
            #expect(adapter.finished(input, expected: expected, admission: gate) == .failure(.duplicate))
            #expect(r.output.bytes == before && r.stream.started == 0)
            #expect(try file("skydive-pass") == input)
        }
    }

    @Test func manualNoticeCannotUnlockQA() throws {
        let r = try Rig()
        defer { r.clean() }
        r.desk.select(.harness)
        r.desk.setQA(true)
        _ = try r.desk.execute(.notify(.blocked, "manual-signal"))
        #expect(r.desk.qaActive)
        r.desk.select(.conversation)
        #expect(!r.desk.reading)
        #expect(throws: SpeechError.denied) { try r.desk.execute(.notify(.passed, "manual-pass")) }
        #expect(r.stream.started == 0)
    }
}
