import Foundation
import ReplyRecognition
import Speech

package enum Timbre: Int, CaseIterable, Sendable {
    case low, medium, high
    package var name: String { ["Низкий", "Средний", "Высокий"][rawValue] }
    var id: String { String(repeating: ["A", "B", "C"][rawValue], count: 20) }
}

protocol Input: Actor {
    func read(at time: Duration) async throws -> Decision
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

/// Для локальных сигналов не существует сетевого транспорта и источника ключа.
struct Offline: KeySource, Transport {
    nonisolated func read() throws -> String { throw SpeechError.denied }
    func start(_ request: URLRequest, voice: Voice, receive: @escaping Receiver) throws -> () -> Void {
        throw SpeechError.denied
    }
}

extension Offline: Accounting {
    nonisolated func reserve(id: String, session: UUID, count: Int, limits: Limits, now: Date) throws -> Set<Scope> {
        throw SpeechError.denied
    }

    nonisolated func settle(id: String, outcome: Outcome, reported: Int?) throws { throw SpeechError.denied }
}

extension SpeechController {
    @MainActor package static func offline(player: any Player) -> SpeechController {
        SpeechController(transport: Offline(), keys: Offline(), ledger: Offline(), player: player,
                         now: { .seconds(ProcessInfo.processInfo.systemUptime) })
    }
}
