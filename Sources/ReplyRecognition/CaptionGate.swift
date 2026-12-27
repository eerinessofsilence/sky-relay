import Foundation

package struct CaptionGate {
    let hopeOnly: Bool
    private struct Candidate: Equatable {
        let text: String
        let bounds: CGRect
        let pattern: Int?
    }
    private var pending: Candidate?
    package private(set) var since = Duration.zero
    private var revisionDelay = Duration.zero
    package var threshold: Duration? {
        guard let pending, let base = Self.stability(for: pending.text) else { return nil }
        return max(base, revisionDelay)
    }
    private var previousPanels = Set<Int>()
    private var spoken = Set<String>()

    package init(hopeOnly: Bool) { self.hopeOnly = hopeOnly }

    package mutating func resetCandidate() {
        pending = nil
    }

    package static func key(_ text: String) -> String {
        var key = text
        while let last = key.last, ".!?".contains(last) { key.removeLast() }
        return key
    }

    package mutating func ready(_ caption: Caption, at now: Duration, canSend: Bool = true) -> Bool {
        previousPanels.formUnion(caption.history)
        guard !previousPanels.contains(caption.pattern) else {
            resetCandidate()
            return false
        }
        return ready(caption.reply.text, bounds: caption.bounds, at: now,
                     canSend: canSend, pattern: caption.pattern)
    }

    package mutating func ready(_ text: String, bounds: CGRect, at now: Duration,
                        canSend: Bool = true, pattern: Int? = nil) -> Bool {
        // Сравнение без конечного знака только для защиты от повторной оплаты.
        // Провайдер получает исходную строку без добавления пунктуации.
        let key = Self.key(text)
        guard !key.isEmpty, !spoken.contains(key),
              !hopeOnly || (spoken.isEmpty && text == "Sound check.") else {
            pending = nil
            revisionDelay = .zero
            return false
        }
        // Для подтверждённого отпечатка перенос неизменных букв по экрану
        // не сбрасывает таймер. Их принадлежность отслеживает CaptionQueue.
        let candidate = Candidate(text: text, bounds: pattern == nil ? bounds : .zero, pattern: pattern)
        guard pending == candidate else {
            // У растущей строки учитываем самый длинный интервал между правками.
            if let pending, pending.text != text {
                let gap = now - since
                // Быстрая печать и медленная генерация с паузами требуют
                // разной выдержки. Смещение блока само по себе не правка.
                let delay: Duration = gap <= .milliseconds(400) ? .milliseconds(600)
                    : min(.milliseconds(1500), gap + .milliseconds(420))
                // Целый абзац пришёл одним обновлением после черновика.
                // Медленный набор по слову и короткие промежуточные фразы
                // по-прежнему требуют полной адаптивной выдержки.
                let paragraph = text.count > 80 && text.count - pending.text.count >= 32 &&
                    text.hasPrefix(pending.text) && text.last.map { ".!?".contains($0) } == true
                let fastFinish = gap <= .milliseconds(400) && revisionDelay <= .milliseconds(600) &&
                    text.count > 80 && text.last.map { ".!?".contains($0) } == true
                revisionDelay = paragraph || fastFinish ? .milliseconds(460) : max(revisionDelay, delay)
            }
            pending = candidate
            since = now
            return false
        }
        guard canSend, let stability = Self.stability(for: text),
              now - since >= max(stability, revisionDelay) else { return false }
        pending = nil
        revisionDelay = .zero
        spoken.insert(key)
        return true
    }

    private static let unfinished: Set<String> = [
        "не", "и", "или", "но", "что", "чтобы", "в", "во", "на", "из", "для", "по", "при", "к", "с",
        "and", "or", "but", "the", "to", "of", "for", "with", "from", "is", "are"
    ]

    package static func stability(for text: String) -> Duration? {
        guard !text.hasSuffix(".."), !text.hasSuffix("…"), let last = text.last else { return nil }
        for (open, close) in [("(", ")"), ("[", "]"), ("«", "»"), ("“", "”")] {
            guard text.components(separatedBy: open).count == text.components(separatedBy: close).count
            else { return nil }
        }
        guard text.filter({ $0 == "\"" }).count.isMultiple(of: 2) else { return nil }
        if ".!?".contains(last) {
            return text.count <= 80 ? .milliseconds(350) : .milliseconds(420)
        }
        guard last.isLetter || last.isNumber || "%)]»”\"".contains(last),
              let tail = text.split(separator: " ").last,
              !unfinished.contains(tail.lowercased()) else { return nil }
        let finishedQuote = "»”\"".contains(last) && text.dropLast().last.map { ".!?".contains($0) } == true
        if finishedQuote { return .milliseconds(460) }
        return text.count > 80 ? .milliseconds(640) : .milliseconds(720)
    }
}
