import Foundation

package enum Privacy {
    // Эвристики для S1. При совпадении отбрасываем всю реплику.
    package static func suspect(_ text: String) -> Bool {
        let lower = text.precomposedStringWithCompatibilityMapping.lowercased()
        let folded = lower.map { substitutions[$0] ?? $0 }
        let compact = String(folded.filter { $0.isLetter || $0.isNumber })
        if markers.contains(where: compact.contains) { return true }
        // После склейки слов «по тропинке» тоже содержит латинское OTP.
        // Не считаем маркером сочетание русских букв внутри обычной речи.
        if compact.contains("otp") {
            let masked = lower.replacingOccurrences(of: #"(?<=[а-яё])о\s*тр(?=[а-яё]{2,})"#,
                                                    with: " ", options: .regularExpression)
            let remainder = String(masked.map { substitutions[$0] ?? $0 }.filter { $0.isLetter || $0.isNumber })
            if remainder.contains("otp") { return true }
        }
        return patterns.contains { lower.range(of: $0, options: .regularExpression) != nil }
    }

    private static let substitutions: [Character: Character] = [
        "0": "o", "1": "i", "а": "a", "е": "e", "о": "o", "р": "p",
        "с": "c", "х": "x", "к": "k", "у": "y", "т": "t",
    ]
    private static let markers = [
        "password", "passwd", "apikey", "token", "bearer", "secret", "sessionid",
        "privatekey", "парол", "токен", "кодподтверждения",
        "одноразов", "паспорт", "телефон", "адрес", "фамилия", "фио", "логин",
    ].map { String($0.map { substitutions[$0] ?? $0 }) }

    private static let patterns = [
        #"[@`{}<>=$\\/]|:\s*[/\\]|\bwww\s*\."#,
        #"\b[\p{L}\d-]+\.(?:com|net|org|ru|io|local|internal|lan|test|invalid)\b"#,
        #"\blocalhost\b|\b(?:\d{1,3}\s*\.\s*){3}\d{1,3}\b|::[0-9a-f]"#,
        #"\b(?:s\s*[kк]|ghp|xoxb)\s*[-_]|[\da-z_-]{20,}"#,
        #"\b[кk]\s*л\s*ю\s*ч|^[a-z_][\w.-]*:\s+\w"#,
        #"(?:\d[\s().+-]*){6,}|\b\d{4,}\b|\b(?:[кk][оo0]д|pin|[cс][oо0]de)\s*:?\s*\d"#,
        #"\b(?:sudo|curl|chmod|git|bash|ssh|export|func|class|import|var|let|const|def|return)\b"#,
        #"\b(?:открой|выполни|запусти|удали|отправь|open|run|delete|send)\b"#,
    ]
}
