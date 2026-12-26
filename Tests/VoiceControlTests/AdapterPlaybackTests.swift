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

extension AdapterPlaybackTests {
    @Test func crossedTicketsAndConflictingRedelivery() throws {
        let r = try Rig()
        defer { r.clean() }
        func attempt(_ ticket: String) throws -> (Attempt, Admission) {
            func bytes(_ fileName: String) throws -> Data {
                Data(String(decoding: try file(fileName), as: UTF8.self)
                    .replacingOccurrences(of: "ticket-01", with: ticket).utf8)
            }
            let attempts = try JSONDecoder().decode([String: Attempt].self, from: bytes("attempts"))
            return (try #require(attempts["skydive"]), try JSONDecoder().decode(Admission.self, from: bytes("admission")))
        }
        let (first, gate) = try attempt("ticket-01")
        let (second, other) = try attempt("ticket-02")
        let desk = r.desk
        desk.select(.harness)
        let adapter = EventAdapter(deliver: desk.accept)
        for (ticket, route) in [(first, gate), (second, other)] {
            #expect(adapter.recorded(.started(ticket, route), run: "run-01") == .success(.started))
            r.output.finish()
        }
        let finish = try file("skydive-pass")
        #expect(adapter.finished(finish, expected: first, admission: gate) == .success(.passed))
        r.output.finish()
        #expect(desk.qaActive)
        let conflict = Data(String(decoding: finish, as: UTF8.self).replacingOccurrences(of: "PASS", with: "FAIL").utf8)
        let fresh = EventAdapter(deliver: desk.accept)
        #expect(fresh.finished(conflict, expected: first, admission: gate) == .failure(.unavailable))
        #expect(desk.qaActive && !desk.busy)
        try desk.reconcileClosedQA(run: "run-01", ticket: "ticket-02")
        #expect(!desk.qaActive && !desk.busy)
        #expect(fresh.recorded(.started(second, other), run: "run-01") == .failure(.unavailable))
        #expect(!desk.qaActive)
    }
}
