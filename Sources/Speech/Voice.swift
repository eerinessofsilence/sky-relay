import Foundation
import ReplyRecognition

package enum SpeechError: Error, Equatable {
    case offline, denied, expired, duplicate, sensitive, key, address, storage, length, limit
    case provider(Int, ProviderCode), http(Int), format, timeout, interrupted, player, missingPhrase, invalidManifest
}

package enum Model: String, Codable {
    case flash = "eleven_flash_v2_5"
    case turbo = "eleven_v4_turbo"
}

package struct Voice: Codable, Equatable {
    package let id: String
    package let model: Model

    package init(id: String, model: Model) throws {
        guard id.utf8.count == 20, id.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }) else { throw SpeechError.address }
        self.id = id
        self.model = model
    }
}

package struct Pilot {
    package static let text = """
    Проверка дашборда завершена. Фильтр работает, но при выборе двух платформ возникает ошибка.
    В Скайдайве осталось двадцать восемь процентов лимита. Продолжаю через Computer Use.
    Первая партия завершена. Две проверки прошли успешно. Для третьей требуется твоё решение.
    В проекте synthetic-agent выбрано 5 из 10 публикаций для Instagram и LinkedIn.
    """
    package static let perSample = text.utf16.count
    package static let total = 4 * perSample
    package static let cap = 2_000
    package static func cost(_ units: Int) -> Decimal { Decimal(units) * 4 / 100_000 }

    let id: UUID
    let voices: [Voice]

    package init(id: UUID, candidates: [String], finalist: String) throws {
        guard candidates.count == 3, Set(candidates).count == 3,
              candidates.contains(finalist), Self.total <= Self.cap else { throw SpeechError.denied }
        self.id = id
        voices = try candidates.map { try Voice(id: $0, model: .flash) }
            + [Voice(id: finalist, model: .turbo)]
    }
}

/// Явный допуск для одной сессии. Нет разрешения по умолчанию.
/// Проверка источника повторяется перед отправкой и каждым буфером.
package struct Approval {
    package enum Purpose {
        case conversation(Voice, stillVerified: @MainActor () -> Bool)
        case pilot(Pilot)
        case approved(LiveProfile, LiveLine, stillVerified: @MainActor () -> Bool)
    }
    let session: Session
    let purpose: Purpose
    let limits: Limits

    let captionNumber: Int?
    package init(session: Session, purpose: Purpose, limits: Limits, captionNumber: Int? = nil) {
        self.captionNumber = captionNumber
        self.session = session
        self.purpose = purpose
        self.limits = limits
    }
}

struct Order {
    let id: String
    let voice: Voice
    let text: String
    let created: Duration
    var language: String? = nil

    init(approved approval: Approval, now: Duration, dictionary: Pronunciation = .empty) throws {
        guard case let .approved(profile, line, _) = approval.purpose else { throw SpeechError.denied }
        id = "\(approval.session.id):confirmed" + (approval.captionNumber.map { ":\($0)" } ?? "")
        voice = profile.voice(line.language)
        language = line.language.rawValue
        text = try dictionary.apply(line.text)
        created = now
    }

    init(reply: VerifiedReply, approval: Approval) throws {
        guard reply.session == approval.session, case let .conversation(voice, _) = approval.purpose
        else { throw SpeechError.denied }
        guard !Privacy.suspect(reply.text) else { throw SpeechError.sensitive }
        id = "\(reply.session.id):\(reply.session.generation):\(reply.sequence)"
        self.voice = voice
        text = reply.text
        created = reply.capturedAt
    }

    init(slot: Int, approval: Approval, now: Duration) throws {
        guard case let .pilot(plan) = approval.purpose, plan.voices.indices.contains(slot)
        else { throw SpeechError.denied }
        id = "\(plan.id):pilot:\(slot)"
        voice = plan.voices[slot]
        text = Pilot.text
        created = now
    }
}

struct Payload: Codable {
    let text: String
    let model_id: String
    var language_code: String? = nil
    var units: Int { text.utf16.count }
}

enum ElevenLabs {
    static func endpoint(_ voice: Voice) throws -> URL {
        let checked = try Voice(id: voice.id, model: voice.model)
        guard let url = URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(checked.id)/stream?output_format=pcm_24000")
        else { throw SpeechError.address }
        return url
    }

    static func request(voice: Voice, payload: Payload, key: String) throws -> URLRequest {
        guard !key.isEmpty, key.utf8.allSatisfy({ (33...126).contains($0) }) else { throw SpeechError.key }
        guard payload.model_id == voice.model.rawValue else { throw SpeechError.denied }
        var request = URLRequest(url: try endpoint(voice))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.httpBody = try JSONEncoder().encode(payload)
        return request
    }
}
