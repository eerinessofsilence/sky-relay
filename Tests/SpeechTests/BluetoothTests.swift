import Foundation
import Testing
@testable import Speech

/// Выход с задержкой 300 мс. Уведомление о фактическом проигрывании
/// запаздывает относительно готовности узла принять новые сэмплы.
@MainActor private final class DelayedSink: BufferedPlayer {
    var recoveryBytes = 0
    var now = 0, tail = 0
    var gaps: [Int] = []
    var completions: [(Int, @MainActor @Sendable () -> Void)] = []
    var samples = Data()
    var finalCount = 0
    func schedule(_ pcm: Data, played: @escaping @MainActor @Sendable () -> Void) {
        enqueue(pcm, final: true, played: played)
    }
    func enqueue(_ pcm: Data, final: Bool, played: @escaping @MainActor @Sendable () -> Void) {
        let start = max(now, tail)
        if start > tail { gaps.append(start - tail) }
        tail = start + pcm.count / 48
        samples.append(pcm)
        if final { finalCount += 1 }
        completions.append((final ? tail + 300 : start, played))
    }
    func drain() {
        while !completions.isEmpty {
            let (time, callback) = completions.removeFirst()
            now = max(now, time)
            callback()
        }
    }
    func stop() { completions.removeAll() }
}

@MainActor struct BluetoothTests {
    @Test func deviceBufferAndStop() async throws {
        let f = try Fixture()
        let sink = DelayedSink()
        let controller = SpeechController(transport: f.wire, keys: TestKey(), ledger: f.files.ledger,
            player: sink, now: { f.time }, date: { instant })
        try controller.activate(f.approval)
        try await controller.speak(f.reply())
        f.wire.header()
        f.wire.push(Data(count: PCM.preroll))
        #expect(sink.completions.isEmpty)
        f.wire.push(Data(count: 2))
        #expect(sink.samples.count == PCM.preroll && sink.finalCount == 0)
        let late = try #require(sink.completions.first).1
        controller.stop()
        late()
        f.wire.end()
        #expect(sink.completions.isEmpty && !controller.canReplay && !controller.busy)
    }

    @Test func sampleWaitsForWholeResponse() async throws {
        let f = try Fixture()
        let sink = DelayedSink()
        let controller = SpeechController(transport: f.wire, keys: TestKey(), ledger: f.files.ledger,
            player: sink, now: { f.time }, date: { instant })
        let profile = try LiveProfile(nik: voiceID, hope: String(repeating: "H", count: 20), monthly: 30)
        try controller.activate(Approval(session: f.scene.session,
            purpose: .approved(profile, .example(.english), stillVerified: { true }), limits: limits))
        try await controller.speakApproved()
        f.wire.header()
        let data = Data(repeating: 23, count: 96000)
        f.wire.push(data)
        #expect(sink.completions.isEmpty)
        f.wire.end()
        sink.drain()
        #expect(sink.gaps.isEmpty && sink.samples == data && sink.finalCount == 1)
        #expect(controller.canReplay)
        controller.stop()
    }

    @Test func latePlaybackAcknowledgments() async throws {
        let f = try Fixture()
        let sink = DelayedSink()
        let controller = SpeechController(transport: f.wire, keys: TestKey(), ledger: f.files.ledger,
            player: sink, now: { f.time }, date: { instant })
        try controller.activate(f.approval)
        try await controller.speak(f.reply())
        let data = Data(repeating: 33, count: 28800)
        f.wire.header(size: data.count)
        f.wire.push(data)
        f.wire.end()
        sink.drain()
        #expect(sink.gaps.isEmpty)
        #expect(sink.samples == data)
        #expect(sink.finalCount == 1)
        #expect(controller.canReplay)
        controller.stop()
    }
}

extension BluetoothTests {
    @Test func resumeOnlyUnconfirmedBuffersAndIgnoreLateCallbacks() async throws {
        let f = try Fixture()
        let sink = DelayedSink()
        let controller = SpeechController(transport: f.wire, keys: TestKey(), ledger: f.files.ledger,
            player: sink, now: { f.time }, date: { instant })
        try controller.activate(f.approval)
        try await controller.speak(f.reply())
        let prefix = Data(repeating: 35, count: PCM.preroll)
        let tail = Data(repeating: 57, count: 9600)
        f.wire.header(size: prefix.count + tail.count)
        f.wire.push(prefix + tail)
        f.wire.end()
        sink.completions.removeFirst().1()
        let obsolete = try #require(sink.completions.first).1
        controller.suspendOutput()
        sink.samples.removeAll()
        controller.resumeOutput()
        obsolete()
        #expect(controller.busy)
        sink.drain()
        #expect(sink.samples == tail && controller.canReplay)
        controller.stop()
    }
}

extension BluetoothTests {
    @Test func missingPlaybackCallbackExpires() async throws {
        let f = try Fixture()
        try await f.start()
        f.wire.header()
        f.wire.push(Data(count: 2400))
        f.wire.end()
        f.controller.suspendOutput()
        f.time += .seconds(5)
        f.controller.tick()
        #expect(f.controller.busy)
        f.controller.resumeOutput()
        f.time += .seconds(5)
        f.controller.tick()
        #expect(!f.controller.busy && f.controller.error == .player)
        #expect(f.wire.requests.count == 1)
    }

    @Test func skipWhileRequestFinishesInBackground() async throws {
        let f = try Fixture()
        let sink = DelayedSink()
        let controller = SpeechController(transport: f.wire, keys: TestKey(), ledger: f.files.ledger,
            player: sink, now: { f.time }, date: { instant }, settleInBackground: true)
        try controller.activate(f.approval)
        try await controller.speak(f.reply())
        f.wire.header()
        f.wire.push(Data(count: PCM.preroll + 2))
        controller.skip()
        #expect(controller.awaitingResponse && sink.completions.isEmpty)
        let before = sink.samples.count
        f.wire.push(Data(count: 4800))
        f.wire.end()
        f.wire.end()
        for _ in 0..<100 where controller.busy { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!controller.busy && !controller.canReplay && before == sink.samples.count)
        #expect(f.wire.requests.count == 1)
        #expect(try f.usage().unknown == 0)
        #expect(try f.usage().reportedCost == 11)
        controller.stop()
    }

    @Test func rewindConsumedButNotYetAudible() async throws {
        let f = try Fixture()
        let sink = DelayedSink()
        sink.recoveryBytes = 4800
        let controller = SpeechController(transport: f.wire, keys: TestKey(), ledger: f.files.ledger,
            player: sink, now: { f.time }, date: { instant })
        try controller.activate(f.approval)
        try await controller.speak(f.reply())
        let sound = Data((0..<48000).map { UInt8($0 % 251) })
        f.wire.header()
        f.wire.push(sound)
        f.wire.end()
        sink.completions.removeFirst().1()
        controller.suspendOutput()
        sink.samples.removeAll()
        controller.resumeOutput()
        sink.drain()
        #expect(sink.samples == sound.dropFirst(PCM.preroll - sink.recoveryBytes))
        #expect(controller.canReplay)
        controller.stop()
    }
}
