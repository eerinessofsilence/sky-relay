import AVFoundation
import Foundation
import Testing
@testable import Speech

@MainActor struct StreamTests {
    @Test func pooledSessionIsolatesCallbacks() throws {
        // Задачи остаются приостановленными. События делегата подаём вручную.
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "https://example.invalid/test"))
        let first = session.dataTask(with: url)
        let next = session.dataTask(with: url)
        let delegate = StreamDelegate()
        var events = [String]()
        delegate.receivers[first.taskIdentifier] = { _ in events.append("old") }
        delegate.receivers[next.taskIdentifier] = { event in
            switch event {
            case .bytes: events.append("new")
            case .end: events.append("end")
            default: events.append("unexpected")
            }
        }
        delegate.receivers.removeValue(forKey: first.taskIdentifier)
        delegate.urlSession(session, dataTask: first, didReceive: Data([1]))
        delegate.urlSession(session, task: first, didCompleteWithError: URLError(.cancelled))
        delegate.urlSession(session, dataTask: next, didReceive: Data([2]))
        delegate.urlSession(session, task: next, didCompleteWithError: nil)
        delegate.urlSession(session, task: next, didCompleteWithError: nil)
        #expect(events == ["new", "end"] && delegate.receivers.isEmpty)
    }

    @Test func adaptivePrerollRequiresFastDelivery() throws {
        for elapsed in [Duration.milliseconds(50), .milliseconds(150)] {
            var pcm = PCM()
            try pcm.accept("audio/pcm", size: nil)
            try pcm.append(Data(count: 6000))
            pcm.observeArrival(elapsed: .zero)
            try pcm.append(Data(count: 6002))
            pcm.observeArrival(elapsed: elapsed)
            let chunk = try pcm.next(final: false, device: true)
            if elapsed < .milliseconds(60) {
                #expect(chunk?.count == 12000)
            } else {
                #expect(chunk == nil)
            }
        }
    }

    @Test func pcmBufferWithoutAudioDevice() throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let bytes = Data([0, 128, 0, 0, 0, 64, 255, 127])
        let buffer = try AudioOutput.decode(bytes, format: format)
        let channel = try #require(buffer.floatChannelData?[0])
        #expect(buffer.frameLength == 4)
        #expect(channel[0] == -1 && channel[1] == 0)
        #expect(channel[2] == 0.5 && channel[3] == Float(32767) / 32768)
        let stereo = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 2))
        #expect(throws: SpeechError.format) { try AudioOutput.decode(bytes, format: stereo) }
    }

    @Test func streamingAndReplay() async throws {
        let f = try Fixture()
        let reply = try f.reply()
        try f.controller.activate(f.approval)
        try await f.controller.speak(reply)
        let request = try #require(f.wire.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.url == (try ElevenLabs.endpoint(f.voice)))
        let body = try JSONSerialization.jsonObject(with: #require(request.httpBody)) as? [String: String]
        #expect(body == ["text": "Готово", "model_id": "eleven_flash_v2_5"])
        #expect(try f.usage().unknown == 6)
        f.wire.header(type: "audio/pcm; rate=24000; channels=1", size: 12_006)
        let bytes = Data((0..<12_006).map { UInt8(truncatingIfNeeded: $0) })
        f.wire.push(bytes.prefix(1))
        f.wire.push(bytes[1..<2399])
        #expect(f.output.samples.isEmpty)
        f.wire.push(bytes[2399..<2401])
        #expect(f.output.samples == bytes.prefix(2400))
        f.wire.push(bytes.dropFirst(2401))
        #expect(f.output.acknowledgments.count == 3)
        f.wire.end()
        f.output.drain()
        #expect(f.output.samples == bytes)
        #expect(!f.controller.busy)
        try f.controller.replay()
        f.output.drain()
        #expect(f.output.samples == bytes + bytes)
        await #expect(throws: SpeechError.duplicate) { try await f.controller.speak(reply) }
        #expect(f.wire.requests.count == 1)
        #expect(try f.usage().unknown == 0)
        #expect(try f.usage().session == 6)
        #expect(try f.usage().measuredUnits == 6)
        #expect(try f.usage().reportedCost == 11)
        f.controller.stop()
        #expect(throws: SpeechError.denied) { try f.controller.replay() }
    }

    @Test(arguments: [400, 401, 403, 429, 500, 503, 302])
    func status(_ code: Int) async throws {
        let f = try Fixture()
        try await f.start()
        f.wire.header(code)
        f.wire.push(Data(repeating: 0, count: 3000))
        f.wire.end()
        #expect(f.controller.error == .http(code))
        #expect(f.output.samples.isEmpty)
        #expect(f.wire.requests.count == 1)
        #expect(try f.usage().unknown == 6)
        if code == 401 || code == 403 {
            #expect(throws: SpeechError.key) { try f.controller.activate(f.approval) }
        }
    }

    @Test func badResponses() async throws {
        let invalid: [(Wire) -> Void] = [
            { $0.header(type: "application/json") }, { $0.header(type: "audio/mpeg") },
            { $0.header(type: "audio/pcm; rate=44100") }, { $0.header(type: "audio/pcm; channels=2") },
            { $0.header(size: PCM.maximum + 2) }, { $0.header(size: 3) },
            { $0.header(url: URL(string: "https://example.invalid/")) },
            { $0.header(); $0.push(Data([1, 2, 3])) },
            { $0.header(size: 10); $0.push(Data([1, 2])) },
            { $0.header(); $0.push(Data("RIFF".utf8)) },
            { $0.header(); $0.push(Data(count: PCM.maximum + 1)) },
            { $0.push(Data(count: 2400)) },
        ]
        for (i, action) in invalid.enumerated() {
            let f = try Fixture()
            try await f.start()
            action(f.wire)
            f.wire.end()
            #expect(f.controller.error != nil, "Ответ №\(i)")
            #expect(f.output.samples.isEmpty)
            #expect(f.wire.requests.count == 1)
            #expect(try f.usage().unknown == 6, "Ответ №\(i)")
        }
    }

    @Test func cancellationAndLateDelivery() async throws {
        let f = try Fixture()
        let reply = try f.reply()
        try f.controller.activate(f.approval)
        f.controller.stop()
        await #expect(throws: SpeechError.denied) { try await f.controller.speak(reply) }
        #expect(f.wire.requests.isEmpty)
        try f.controller.activate(f.approval)
        try await f.controller.speak(reply)
        let old = try #require(f.wire.callbacks.first)
        f.controller.pause()
        #expect(f.wire.cancelled == 1)
        try f.controller.activate(f.approval)
        await #expect(throws: SpeechError.duplicate) { try await f.controller.speak(reply) }
        try await f.controller.speak(f.reply())
        old(.response(url: try ElevenLabs.endpoint(f.voice), status: 200, type: "audio/pcm", size: nil, reported: nil))
        old(.bytes(Data(count: 2400)))
        old(.end)
        #expect(f.output.samples.isEmpty)
        f.wire.header()
        f.wire.push(Data(count: 10000))
        let callback = try #require(f.output.acknowledgments.first)
        f.controller.stop()
        callback()
        f.wire.end()
        #expect(f.output.samples.count == 7200)
        #expect(f.output.acknowledgments.isEmpty)
        #expect(f.wire.requests.count == 2)
        #expect(try f.usage().unknown == 12)
    }

    @Test func timeoutAndBreak() async throws {
        for test in 0...3 {
            let f = try Fixture()
            try await f.start()
            if test > 0 {
                f.wire.header()
                f.output.broken = test == 3
                f.wire.push(Data(count: 2400))
            }
            if test == 2 { f.wire.callbacks.last?(.failure(.interrupted)) }
            f.time += .seconds(test == 0 ? 10 : 5)
            f.controller.tick()
            #expect(f.controller.error == [SpeechError.timeout, .timeout, .interrupted, .player][test])
            #expect(f.wire.cancelled == 1)
            #expect(f.output.acknowledgments.isEmpty)
            #expect(f.wire.requests.count == 1)
            #expect(try f.usage().unknown == 6)
        }
    }

    @Test func refusedBeforePost() async throws {
        let f = try Fixture(available: false)
        await #expect(throws: SpeechError.key) { try await f.start() }
        #expect(f.wire.requests.isEmpty)
        #expect(try f.usage().session == 0)
        let g = try Fixture()
        g.wire.refuse = true
        await #expect(throws: SpeechError.address) { try await g.start() }
        #expect(g.wire.requests.isEmpty)
        #expect(try g.usage().session == 0)
        g.verified = false
        #expect(throws: SpeechError.denied) { try g.controller.activate(g.approval) }
        #expect(throws: SpeechError.address) { try Voice(id: "../invalid?x=1", model: .flash) }
    }

    @Test func sourceLost() async throws {
        let f = try Fixture()
        try await f.start()
        f.wire.header()
        f.verified = false
        f.wire.push(Data(count: 4000))
        #expect(f.controller.error == .denied)
        #expect(f.output.samples.isEmpty)
        #expect(f.wire.cancelled == 1)
    }
}
