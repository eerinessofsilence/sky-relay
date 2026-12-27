import AVFoundation
import Foundation

/// Системный синтез пишет только в память. Звук всегда выводит общий плеер.
package enum SystemVoice {
    private struct Samples: Sendable {
        let rate: Double
        let values: [Float]
    }

    private static func collect(_ buffer: AVAudioBuffer, into stream: AsyncThrowingStream<Samples, Error>.Continuation) {
        guard let pcm = buffer as? AVAudioPCMBuffer else { stream.finish(throwing: SpeechError.format); return }
        let n = Int(pcm.frameLength)
        if n == 0 { stream.finish(); return }
        let rate = pcm.format.sampleRate
        guard pcm.format.channelCount == 1, (8000...96000).contains(rate), n <= Int(rate) * 60 else {
            stream.finish(throwing: SpeechError.format)
            return
        }
        let values: [Float]
        if let p = pcm.floatChannelData {
            values = Array(UnsafeBufferPointer(start: p[0], count: n))
        } else if let p = pcm.int16ChannelData {
            values = UnsafeBufferPointer(start: p[0], count: n).map { Float($0) / 32768 }
        } else {
            stream.finish(throwing: SpeechError.format)
            return
        }
        if case .dropped = stream.yield(Samples(rate: rate, values: values)) {
            stream.finish(throwing: SpeechError.length)
        }
    }

    static func convert(_ samples: [Float], rate: Double) throws -> Data {
        guard (8000...96000).contains(rate), !samples.isEmpty, samples.count <= Int(rate) * 60 else {
            throw SpeechError.format
        }
        let n = Int(Double(samples.count) * 24000 / rate)
        var mono = [Int16]()
        mono.reserveCapacity(n)
        for index in 0..<n {
            let position = Double(index) * rate / 24000
            let i = Int(position)
            let value = samples[i] + (samples[min(i + 1, samples.count - 1)] - samples[i]) * Float(position - Double(i))
            guard value.isFinite else { throw SpeechError.format }
            mono.append(Int16(max(-1, min(1, value)) * 32767).littleEndian)
        }
        return mono.withUnsafeBytes { Data($0) }
    }

    @MainActor package static func render(_ text: String, language: SpokenLanguage) async throws -> Data {
        guard !text.isEmpty, text.utf16.count <= 500 else { throw SpeechError.length }
        let locale = language == .russian ? "ru-RU" : "en-US"
        guard let voice = AVSpeechSynthesisVoice(language: locale),
              voice.identifier.hasPrefix("com.apple."), voice.language.hasPrefix(language.rawValue),
              !voice.voiceTraits.contains(.isPersonalVoice) else { throw SpeechError.missingPhrase }
        let synth = AVSpeechSynthesizer()
        let line = AVSpeechUtterance(string: text)
        line.voice = voice
        let (stream, continuation) = AsyncThrowingStream<Samples, Error>.makeStream(bufferingPolicy: .bufferingOldest(256))
        let timeout = Task {
            try await Task.sleep(for: .seconds(15))
            continuation.finish(throwing: SpeechError.timeout)
        }
        defer {
            timeout.cancel()
            continuation.finish()
            synth.stopSpeaking(at: .immediate)
        }
        try Task.checkCancellation()
        synth.write(line) { @Sendable buffer in collect(buffer, into: continuation) }
        var rate = 0.0
        var values = [Float]()
        for try await block in stream {
            if rate == 0 { rate = block.rate }
            guard rate == block.rate, values.count + block.values.count <= Int(rate) * 60 else {
                throw SpeechError.format
            }
            values += block.values
        }
        try Task.checkCancellation()
        let samples = values, frequency = rate
        return try await Task.detached { try convert(samples, rate: frequency) }.value
    }
}
