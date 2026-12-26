import AVFoundation
import Foundation

struct PCM {
    static let maximum = 24_000 * 2 * 60
    static let block = 2_400 // 50 мс, моно, signed 16-bit little endian
    private(set) var data = Data()
    private var offset = 0
    private var expected: Int?
    private var ready = false

    mutating func accept(_ type: String, size: Int?) throws {
        let parts = type.lowercased().components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) }
        guard !ready, parts.first == "audio/pcm",
              parts.dropFirst().allSatisfy({ ["rate=24000", "channels=1", "bits=16"].contains($0) })
        else { throw SpeechError.format }
        if let size {
            guard size > 0, size <= Self.maximum, size.isMultiple(of: 2) else { throw SpeechError.format }
        }
        expected = size
        ready = true
    }

    mutating func append(_ bytes: Data) throws {
        guard ready, bytes.count <= (expected ?? Self.maximum) - data.count else { throw SpeechError.format }
        let checkingHeader = data.count < 4
        data.append(bytes)
        if checkingHeader {
            for signature in ["RIFF", "ID3", "OggS", "fLaC", "{\"", "[{"] where data.starts(with: signature.utf8) {
                throw SpeechError.format
            }
        }
    }

    func validateEnd() throws {
        guard ready, !data.isEmpty, data.count.isMultiple(of: 2),
              expected == nil || expected == data.count else { throw SpeechError.interrupted }
    }

    // По умолчанию запас 400 мс при старте. Оставляем хвост для единственного
    // подтверждения фактического проигрывания даже при пакете ровно в блок.
    static let preroll = 8 * block
    // Сокращаем запас до 250 мс лишь при быстром поступлении нескольких порций.
    private var packets = 0
    private var startSize = Self.preroll
    mutating func observeArrival(elapsed: Duration) {
        guard offset == 0 else { return }
        packets += 1
        if packets >= 2 && elapsed <= .milliseconds(60) && data.count >= 5 * Self.block + 2 {
            startSize = 5 * Self.block
        }
    }
    var empty: Bool { data.count == offset }

    mutating func rewindScheduled(_ count: Int) {
        offset = max(0, offset - count)
    }

    mutating func next(final: Bool, device: Bool = false) throws -> Data? {
        let count = data.count - offset
        let length = device ? (offset == 0 ? startSize : 2 * Self.block) : Self.block
        guard count > 0, final || count >= length + (device ? 2 : 0) else { return nil }
        let end = offset + min(count, length)
        defer { offset = end }
        return data.subdata(in: offset..<end)
    }
}

@MainActor package protocol Player {
    /// Подтверждение фактического проигрывания всегда асинхронное.
    func schedule(_ pcm: Data, played: @escaping @MainActor @Sendable () -> Void) throws
    func stop()
}

/// Промежуточный блок освобождает место при потреблении узлом.
/// Последний завершает операцию только после физического вывода.
@MainActor package protocol BufferedPlayer: Player {
    var recoveryBytes: Int { get }
    func enqueue(_ pcm: Data, final: Bool, played: @escaping @MainActor @Sendable () -> Void) throws
}

extension BufferedPlayer {
    package var recoveryBytes: Int { 0 }
    package func schedule(_ pcm: Data, played: @escaping @MainActor @Sendable () -> Void) throws {
        try enqueue(pcm, final: true, played: played)
    }
}

@MainActor package final class AudioOutput: BufferedPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let tempo = AVAudioUnitTimePitch()
    package var speed: Float {
        get { tempo.rate }
        set {
            tempo.rate = min(2, max(0.5, newValue))
            tempo.bypass = newValue == 1
        }
    }
    package var volume: Float {
        get { node.volume }
        set { node.volume = min(1, max(0, newValue)) }
    }
    private let format: AVAudioFormat

    package init() throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)
        else { throw SpeechError.player }
        self.format = format
        engine.attach(node)
        engine.attach(tempo)
        engine.connect(node, to: tempo, format: format)
        engine.connect(tempo, to: engine.mainMixerNode, format: format)
        speed = 1
    }

    static func decode(_ pcm: Data, format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard format.sampleRate == 24_000, format.channelCount == 1, format.commonFormat == .pcmFormatFloat32,
              !pcm.isEmpty, pcm.count.isMultiple(of: 2), pcm.count <= PCM.preroll,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(pcm.count / 2)),
              let samples = buffer.floatChannelData?[0] else { throw SpeechError.format }
        buffer.frameLength = buffer.frameCapacity
        pcm.withUnsafeBytes { bytes in
            for i in 0..<Int(buffer.frameLength) {
                let value = bytes.loadUnaligned(fromByteOffset: i * 2, as: Int16.self)
                samples[i] = Float(Int16(littleEndian: value)) / 32768
            }
        }
        return buffer
    }

    package func enqueue(_ pcm: Data, final: Bool, played: @escaping @MainActor @Sendable () -> Void) throws {
        let buffer = try Self.decode(pcm, format: format)
        if !engine.isRunning { try engine.start() }
        node.scheduleBuffer(buffer, completionCallbackType: final ? .dataPlayedBack : .dataConsumed) { _ in
            Task { @MainActor in played() }
        }
        if !node.isPlaying { node.play() }
    }

    package var recoveryBytes: Int {
        // При смене устройства допустим короткий перекат, чтобы не потерять слово.
        let delay = max(0.25, min(0.6, engine.outputNode.presentationLatency + 0.1))
        return 2 * Int(24_000 * delay * Double(speed))
    }

    package func warmUp() throws {
        if !engine.isRunning { try engine.start() }
    }

    package func silence() { node.stop() }

    package func stop() {
        silence()
        engine.stop()
    }
}
