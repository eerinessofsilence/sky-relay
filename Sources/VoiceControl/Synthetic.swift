import CoreGraphics
import Foundation
import ReplyRecognition
import Speech
import SyntheticFrames

package enum Timbre: Int, CaseIterable, Sendable {
    case low, medium, high
    package var name: String { ["Низкий", "Средний", "Высокий"][rawValue] }
    var id: String { String(repeating: ["A", "B", "C"][rawValue], count: 20) }
}

protocol Input: Actor {
    func read(at time: Duration) async throws -> Decision
}

/// В сборке S3 нет фабрики реальных окон. Работа с пикселями остаётся вне MainActor.
actor TestWindow: Input {
    private let scene: Scene
    private let reader: ReplyReader
    private var image: CGImage?

    init(session: Session) {
        let source = Scene(session: session)
        scene = source
        reader = ReplyReader(source: source)
    }

    func read(at time: Duration) throws -> Decision {
        try Task.checkCancellation()
        if image == nil { image = try scene.render("Проверка не пройдена.") }
        guard let image else { throw SpeechError.denied }
        scene.show(image, atTime: time)
        return reader.poll()
    }
}

private struct TestCredential: KeySource {
    func read() throws -> String { UUID().uuidString }
}

/// Сигналы созданы локально. Никаких записей голоса и обращений к сервисам.
enum Signals {
    static func tone(_ index: Int) -> Data {
        var data = Data()
        let frequency = 330.0 + Double(index) * 45
        for n in 0..<7200 {
            let envelope = min(1.0, Double(min(n, 7199 - n)) / 360)
            var sample = Int16(sin(Double(n) * frequency * .pi / 12000) * envelope * 6000).littleEndian
            withUnsafeBytes(of: &sample) { data.append(contentsOf: $0) }
        }
        return data
    }

    // PCM тестовых сигналов одинаков для всех голосов и режимов.
    private static let clips = Dictionary(uniqueKeysWithValues: Phrase.allCases.enumerated().map { ($1, tone($0)) })

    static func library(voice: Voice) throws -> PhraseLibrary {
        return try PhraseLibrary(manifest: .synthetic(voice: voice, clips: clips), approved: voice) {
            guard let clip = clips[$0] else { throw SpeechError.missingPhrase }
            return clip
        }
    }
}

@MainActor final class SimulatedStream: Transport {
    private(set) var started = 0

    func start(_ request: URLRequest, voice: Voice, receive: @escaping Receiver) throws -> () -> Void {
        guard let url = request.url, let tone = Timbre.allCases.first(where: { $0.id == voice.id })
        else { throw SpeechError.denied }
        started += 1
        let job = Task {
            let sound = Signals.tone(tone.rawValue * 3 + (voice.model == .flash ? 0 : 1))
            guard !Task.isCancelled else { return }
            receive(.response(url: url, status: 200, type: "audio/pcm", size: sound.count, reported: nil))
            for offset in stride(from: 0, to: sound.count, by: 2400) {
                try await Task.sleep(for: .milliseconds(20))
                try Task.checkCancellation()
                receive(.bytes(sound.subdata(in: offset..<(offset + 2400))))
            }
            if !Task.isCancelled { receive(.end) }
        }
        return { job.cancel() }
    }

    func controller(ledger: Ledger, player: any Player, now: @escaping () -> Duration) -> SpeechController {
        SpeechController(transport: self, keys: TestCredential(), ledger: ledger, player: player, now: now)
    }
}

@MainActor package final class MenuPlayer: BufferedPlayer {
    private var output: AudioOutput?
    var speed = 100 {
        didSet { output?.speed = Float(speed) / 100 }
    }
    package var volume = 35 {
        didSet { output?.volume = Float(volume) / 100 }
    }

    package init() {}

    private func prepareOutput() throws {
        if output == nil {
            let player = try AudioOutput()
            player.speed = Float(speed) / 100
            output = player
        }
    }

    package func enqueue(_ pcm: Data, final: Bool, played: @escaping @MainActor @Sendable () -> Void) throws {
        try prepareOutput()
        guard let output else { throw SpeechError.player }
        output.volume = Float(volume) / 100
        try output.enqueue(pcm, final: final, played: played)
    }

    private var warm = false
    func warmUp() throws {
        try prepareOutput()
        try output?.warmUp()
        warm = true
    }
    func coolDown() {
        warm = false
        output?.stop()
        output = nil
    }
    package func stop() {
        if warm { output?.silence() } else { output?.stop() }
    }
}
