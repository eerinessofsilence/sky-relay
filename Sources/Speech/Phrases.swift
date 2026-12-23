import Foundation
import CryptoKit

package enum Phrase: String, Codable, CaseIterable, Sendable {
    case started = "qa_started", passed = "qa_passed", failed = "qa_failed"
    case blocked = "qa_blocked", timeout = "qa_timeout", focus = "qa_focus_lost"
    case budget = "qa_budget", native = "native_route", user = "needs_user"
    case implemented = "implementation_done", checks = "checks_passed"
    case uat = "uat_pending", complete = "phase_complete"

    package var text: String {
        switch self {
        case .started: "Начинаю проверку интерфейса"
        case .passed: "Проверка пройдена"
        case .failed: "Обнаружена ошибка"
        case .blocked: "Результат не подтверждён"
        case .timeout: "Время проверки истекло"
        case .focus: "Проверка приостановлена. Потерян фокус окна"
        case .budget: "Недостаточно времени для следующей проверки"
        case .native: "Продолжаю через Computer Use"
        case .user: "Для продолжения требуется твоё решение"
        case .implemented: "Реализация завершена"
        case .checks: "Автоматические проверки пройдены"
        case .uat: "Нужна ручная проверка"
        case .complete: "Фаза завершена"
        }
    }
}

package struct Manifest: Codable {
    package struct Entry: Codable {
        var event: Phrase
        var revision: Int
        var checksum: Data
    }

    var version: Int
    var voice: Voice
    var format: String
    var entries: [Entry]

    package static func synthetic(voice: Voice, clips: [Phrase: Data]) -> Manifest {
        let entries = clips.map { Entry(event: $0.key, revision: 1, checksum: checksum($0.value)) }
        return Manifest(version: 1, voice: voice, format: "pcm_24000", entries: entries)
    }

    static func checksum(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }
}

/// Манифест поступает из доверенного набора. Путь никогда не извлекается из события.
/// Публикация нового набора возможна только после проверки всех файлов.
package struct PhraseLibrary {
    private let clips: [Phrase: Data]

    package init(manifest: Manifest, approved: Voice, read: (Phrase) throws -> Data) throws {
        guard manifest.version == 1, manifest.voice == approved, manifest.format == "pcm_24000",
              manifest.entries.count == Phrase.allCases.count else { throw SpeechError.invalidManifest }
        var staged = [Phrase: Data]()
        for entry in manifest.entries {
            guard entry.revision == 1, staged[entry.event] == nil else { throw SpeechError.invalidManifest }
            guard let data = try? read(entry.event), !data.isEmpty else { throw SpeechError.missingPhrase }
            guard data.count <= 480_000, data.count.isMultiple(of: 2),
                  Manifest.checksum(data) == entry.checksum else { throw SpeechError.invalidManifest }
            staged[entry.event] = data
        }
        clips = staged
    }

    package init(manifest: Manifest, approved: Voice, directory: URL) throws {
        guard directory.isFileURL else { throw SpeechError.invalidManifest }
        try self.init(manifest: manifest, approved: approved) { phrase in
            let url = directory.appendingPathComponent(phrase.rawValue + ".pcm")
            let meta = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard meta.isRegularFile == true, meta.isSymbolicLink != true,
                  let size = meta.fileSize, size <= 480_000 else { throw SpeechError.invalidManifest }
            return try Data(contentsOf: url)
        }
    }

    func clip(_ phrase: Phrase) throws -> Data {
        guard let data = clips[phrase] else { throw SpeechError.missingPhrase }
        return data
    }
}
