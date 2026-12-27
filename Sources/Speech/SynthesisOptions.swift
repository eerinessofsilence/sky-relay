import Foundation
import ReplyRecognition

package enum Engine: String, CaseIterable, Sendable {
    case elevenlabs, local, auto
}

/// Сервер может прислать произвольные данные. За пределы транспорта выходит только код из списка.
package enum ProviderCode: String, Sendable {
    case payment = "payment_issue"
    case quota = "quota_exceeded"
    case invalidKey = "invalid_api_key"
    case permissions = "missing_permissions"
    case voice = "voice_not_found"
    case rate = "rate_limit_exceeded"

    package var explanation: String {
        switch self {
        case .payment: "Проверьте оплату ElevenLabs"
        case .quota: "Проверьте квоту аккаунта и лимит ключа"
        case .invalidKey: "Проверьте ключ ElevenLabs"
        case .permissions: "Проверьте права ключа на синтез"
        case .voice: "Проверьте Voice ID"
        case .rate: "Слишком частые запросы"
        }
    }

    static func failure(status: Int, body: Data) -> SpeechError {
        guard body.count <= 4096,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let detail = object["detail"] as? [String: Any] else { return .http(status) }
        for field in ["status", "code", "type"] {
            guard let name = detail[field] as? String else { continue }
            if let code = Self(rawValue: name) { return .provider(status, code) }
            if name == "payment_required" { return .provider(status, .payment) }
        }
        return .http(status)
    }
}

package struct Pronunciation: Sendable {
    package let words: [String: String]
    package static let empty = Self()
    private init() { words = [:] }

    package init(_ words: [String: String]) throws {
        guard words.count <= 32 else { throw SpeechError.length }
        let protected = ["не", "ни", "нет", "без", "нельзя", "no", "not", "never", "without"]
        for (word, value) in words {
            for part in [word, value] {
                guard part.range(of: #"\A[a-zA-Zа-яА-ЯёЁ]{1,32}\z"#, options: .regularExpression) != nil,
                      !protected.contains(part.lowercased()), !Privacy.suspect(part)
                else { throw SpeechError.denied }
            }
        }
        self.words = words
    }

    package func apply(_ text: String) throws -> String {
        guard !Privacy.suspect(text) else { throw SpeechError.sensitive }
        guard !words.isEmpty else { return text }
        // Одна замена на целое слово. Не трогаем версии, идентификаторы и сокращения с апострофом.
        var result = "", token = ""
        for char in text {
            if char.isLetter || char.isNumber || "_’'".contains(char) {
                token.append(char)
            } else {
                result += words[token] ?? token
                token = ""
                result.append(char)
            }
        }
        result += words[token] ?? token
        guard result.utf16.count <= 500 else { throw SpeechError.length }
        guard !Privacy.suspect(result) else { throw SpeechError.sensitive }
        return result
    }
}

extension SpeechError {
    package var safeReason: String? {
        switch self {
        case let .provider(status, code): "HTTP \(status) · \(code.rawValue) · \(code.explanation)"
        case let .http(status): "HTTP \(status) · причина не указана"
        case .offline: "Нет подключения к сети"
        case .key: "Ключ недоступен"
        case .missingPhrase: "Нет системного голоса для языка"
        default: nil
        }
    }
    package var permitsDeviceFallback: Bool {
        switch self {
        case .key, .offline: true
        case .provider(let n, _), .http(let n): (400...599).contains(n)
        default: false
        }
    }
}
