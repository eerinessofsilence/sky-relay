import Foundation
import ReplyRecognition

package enum SpokenLanguage: String, CaseIterable, Sendable {
    case russian = "ru", english = "en"
    package var name: String { self == .russian ? "Nik" : "Hope" }
    package var example: String { self == .russian ? "Проверка звука." : "Sound check." }

    // Русские ответы с английскими названиями продуктов остаются русскими.
    package static func detect(_ text: String) -> Self {
        if text.unicodeScalars.contains(where: { (0x400...0x52F).contains($0.value) }) { return .russian }
        return text.range(of: "[a-zA-Z]", options: .regularExpression) == nil ? .russian : .english
    }
}

package struct LiveProfile: Sendable {
    package let nik, hope: Voice
    package let monthly: Int

    package init(nik: String, hope: String, monthly: Int) throws {
        guard nik != hope, (1...150000).contains(monthly) else { throw SpeechError.denied }
        self.nik = try Voice(id: nik, model: .flash)
        self.hope = try Voice(id: hope, model: .flash)
        self.monthly = monthly
    }

    package func voice(_ language: SpokenLanguage) -> Voice {
        language == .russian ? nik : hope
    }
}

/// Текст только из каталога или проверенной области. Из CLI этот тип не создаётся.
package enum LiveLine: Sendable {
    case example(SpokenLanguage)
    case response(ReviewedText)
    case notification(Phrase)

    package var text: String {
        switch self {
        case .example(let language): language.example
        case .response(let response): response.text
        case .notification(let event): event.text
        }
    }

    package var language: SpokenLanguage {
        if case .example(let language) = self { return language }
        return SpokenLanguage.detect(text)
    }
    package var units: Int { text.utf16.count }
}
