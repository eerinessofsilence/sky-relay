import Testing
import Foundation
import ReplyRecognition
@testable import Speech

struct OptionsTests {
    @Test func providerCodesAreAllowlisted() {
        let billing = Data(#"{"detail":{"status":"payment_issue","type":"payment_required","message":"private sample"}}"#.utf8)
        #expect(ProviderCode.failure(status: 401, body: billing) == .provider(401, .payment))
        for name in ["quota_exceeded", "invalid_api_key", "missing_permissions", "voice_not_found"] {
            let body = Data(#"{"detail":{"code":"\#(name)"}}"#.utf8)
            #expect(ProviderCode.failure(status: 403, body: body).safeReason?.contains(name) == true)
        }
        for invalid in [Data(), Data(repeating: 1, count: 4097),
                        Data(#"{"detail":{"status":"private sample","message":"payment_issue"}}"#.utf8)] {
            #expect(ProviderCode.failure(status: 401, body: invalid) == .http(401))
        }
        for reason: SpeechError in [.storage, .limit, .sensitive, .timeout, .denied, .interrupted, .format, .player] {
            #expect(!reason.permitsDeviceFallback)
        }
    }

    @Test @MainActor func delegateSeparatesChunkedErrorsFromPCM() throws {
        // Unresumed tasks only. A fixture URL is not resolved.
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let url = try #require(URL(string: "https://example.invalid/"))
        let delegate = StreamDelegate()
        for oversize in [false, true] {
            let task = session.dataTask(with: url)
            var events = [StreamEvent]()
            delegate.receivers[task.taskIdentifier] = { events.append($0) }
            let response = try #require(HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil))
            delegate.urlSession(session, dataTask: task, didReceive: response, completionHandler: { _ in })
            delegate.urlSession(session, dataTask: task, didReceive: Data(#"{"detail":{"status":"pay"#.utf8))
            #expect(events.isEmpty)
            let part = oversize ? Data(count: 4096) : Data(#"ment_issue"}}"#.utf8)
            delegate.urlSession(session, dataTask: task, didReceive: part)
            delegate.urlSession(session, task: task, didCompleteWithError: nil)
            try #require(events.count == 1)
            if case .failure(let reason) = events[0] {
                #expect(reason == (oversize ? .http(401) : .provider(401, .payment)))
            } else { Issue.record("Отказ попал в аудиопоток") }
            #expect(delegate.errors.isEmpty && delegate.receivers.isEmpty)
        }
    }

    @Test func pronunciationIsOnePassAndChecksBothSides() throws {
        let dict = try Pronunciation(["Sky": "Скай", "Скай": "Другое", "ID": "Айди"])
        #expect(try dict.apply("Sky, Skydive ID2 ID не 5, а 15") == "Скай, Skydive ID2 Айди не 5, а 15")
        for value in ["не", "NOT", "two words", "15", "password", "x\n", "ю/я", "a\u{1b}"] {
            #expect(throws: SpeechError.self) { try Pronunciation(["API": value]) }
            #expect(throws: SpeechError.self) { try Pronunciation([value: "API"]) }
        }
        let hidden = try Pronunciation(["pass": "pass", "word": "safe"])
        #expect(throws: SpeechError.sensitive) { try hidden.apply("pass word") }
        let joined = try Pronunciation(["other": "word"])
        #expect(throws: SpeechError.sensitive) { try joined.apply("pass other") }
        let long = try Pronunciation(["X": "Расширение"])
        #expect(throws: SpeechError.length) { try long.apply(String(repeating: "X ", count: 55)) }
    }

    @Test func pcmIsBoundedAndResampled() throws {
        let samples = try SystemVoice.convert(Array(repeating: 0.5, count: 22050), rate: 22050)
        #expect(samples.count == 48000 && samples.prefix(2) == Data([255, 63]))
        #expect(throws: SpeechError.format) { try SystemVoice.convert([Float.nan], rate: 24000) }
        #expect(throws: SpeechError.format) { try SystemVoice.convert([], rate: 24000) }
        #expect(throws: SpeechError.format) { try SystemVoice.convert([0.0], rate: 0) }
    }

    @MainActor @Test func historyEvictionCannotReturnUnrelatedClip() {
        let cache = CaptionAudioCache()
        for i in 0..<17 {
            let key = CaptionAudioCache.Key(text: String(i), voice: nil, language: "en")
            cache.store(Data([UInt8(i)]), for: key)
        }
        #expect(cache.recent(1)?.0 == Data([16]) && cache.recent(16)?.0 == Data([1]))
        #expect(cache.recent(17) == nil && cache.recent(0) == nil)
    }
}
