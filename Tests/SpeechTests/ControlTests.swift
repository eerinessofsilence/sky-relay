import Foundation
import Testing
@testable import Speech

/// Сигнал приходит из фоновой операции после фактической записи резерва.
private struct HeldReservation: Accounting {
    let ledger: Ledger
    let reached: AsyncStream<Void>.Continuation
    let release: DispatchSemaphore

    func reserve(id: String, session: UUID, count: Int, limits: Limits, now: Date) throws -> Set<Scope> {
        let warnings = try ledger.reserve(id: id, session: session, count: count, limits: limits, now: now)
        reached.yield(())
        guard release.wait(timeout: .now() + 5) == .success else { throw SpeechError.timeout }
        return warnings
    }
    func settle(id: String, outcome: Outcome, reported: Int?) throws {
        try ledger.settle(id: id, outcome: outcome, reported: reported)
    }
}

@MainActor struct ControlTests {
    @Test func destinationAllowlist() throws {
        let voice = try Voice(id: voiceID, model: .flash)
        var request = URLRequest(url: try ElevenLabs.endpoint(voice))
        request.httpMethod = "POST"
        try HTTPS.checkDestination(request, voice: voice)
        let original = try ElevenLabs.endpoint(voice).absoluteString
        for (key, value) in [("https:", "http:"), (".io/", ".io.example.invalid/"),
                             (".io/", ".io@host.invalid/"), (voiceID, "other"),
                             ("pcm_24000", "mp3_44100_128")] {
            request.url = URL(string: original.replacingOccurrences(of: key, with: value))
            #expect(throws: SpeechError.address) { try HTTPS.checkDestination(request, voice: voice) }
        }
    }

    @Test func pauseBetweenReservationAndPOST() async throws {
        let f = try Fixture()
        let (events, signal) = AsyncStream<Void>.makeStream()
        let held = HeldReservation(ledger: f.files.ledger, reached: signal, release: DispatchSemaphore(value: 0))
        let controller = SpeechController(transport: f.wire, keys: TestKey(), ledger: held,
                                          player: f.output, now: { f.time }, date: { instant })
        try controller.activate(f.approval)
        let reply = try f.reply()
        let task = Task {
            defer { signal.finish() }
            try await controller.speak(reply)
        }
        for await _ in events {
            #expect(try f.usage().unknown == 6)
            controller.pause()
            held.release.signal()
        }
        await #expect(throws: SpeechError.interrupted) { try await task.value }
        #expect(f.wire.requests.isEmpty)
        #expect(try f.usage().session == 0)
        #expect(controller.mode == .paused)
    }

    @Test func sequentialAndLatestOnly() async throws {
        let f = try Fixture()
        try await f.start()
        let superseded = try f.reply(), newest = try f.reply()
        try await f.controller.speak(superseded)
        try await f.controller.speak(newest)
        await #expect(throws: SpeechError.duplicate) { try await f.controller.speak(superseded) }
        f.wire.header()
        f.wire.push(Data(count: 2400))
        f.wire.end()
        #expect(f.wire.requests.count == 1)
        f.output.drain()
        let deadline = ContinuousClock.now + .seconds(3)
        while f.wire.requests.count < 2 && ContinuousClock.now < deadline { await Task.yield() }
        #expect(f.wire.requests.count == 2)
        f.wire.header()
        f.wire.push(Data(count: 12))
        f.wire.end()
        f.output.drain()
        #expect(try f.usage().session == 12)
        #expect(f.output.samples.count == 2412)
        try f.controller.activate(f.approval)
        await #expect(throws: SpeechError.duplicate) { try await f.controller.speak(newest) }
        #expect(f.wire.requests.count == 2)
        f.controller.stop()
    }

    @Test func expiredAndReplaced() async throws {
        let f = try Fixture()
        try f.controller.activate(f.approval)
        let other = try Fixture()
        await #expect(throws: SpeechError.denied) { try await f.controller.speak(other.reply()) }
        f.time = .seconds(7)
        await #expect(throws: SpeechError.expired) { try await f.controller.speak(f.reply()) }
        f.time = .seconds(120)
        f.controller.tick()
        #expect(f.controller.mode == .paused)
        #expect(f.wire.requests.isEmpty)
    }

    @Test func disallowLimitAndBrokenLedger() async throws {
        let f = try Fixture()
        let capped = Limits(reply: 500, session: 5, day: 10, month: 10, zone: utc)
        try f.controller.activate(Approval(session: f.scene.session, purpose: f.approval.purpose, limits: capped))
        await #expect(throws: SpeechError.limit) { try await f.controller.speak(f.reply()) }
        try Data("damage".utf8).write(to: f.files.ledger.file)
        await #expect(throws: SpeechError.storage) { try await f.start() }
        #expect(f.wire.requests.isEmpty)
    }

    @Test func maskTransportFailure() async throws {
        let f = try Fixture()
        try await f.start()
        let request = try #require(f.wire.requests.first)
        let secret = try #require(request.value(forHTTPHeaderField: "xi-api-key"))
        f.wire.header(429)
        let message = String(reflecting: f.controller.error)
        let database = try Data(contentsOf: f.files.ledger.file)
        for marker in [secret, "Готово", voiceID] {
            let leaked = message.contains(marker) || database.range(of: Data(marker.utf8)) != nil
            #expect(!leaked)
        }
        #expect(f.controller.error == .http(429))
    }
}
