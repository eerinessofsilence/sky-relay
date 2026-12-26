import Foundation
import Testing
import SyntheticFrames
@testable import ReplyRecognition

struct FilterTests {
    @Test func distinguishRussianProseAndCodes() {
        #expect(!Privacy.suspect("Пёс бежит по тропинке."))
        for value in ["О Т Р 12", "ОТР: 5", "otp_code", "oТp 42", "проверка по тропинке OTP 12"] {
            #expect(Privacy.suspect(value))
        }
        #expect(!ReviewedText.canCorrect("Не 5 минут", to: "Не 6 минут"))
        #expect(!ReviewedText.canCorrect("не готов", to: "он готов"))
    }
    // OCR-12. Отказ целиком, включая случай потери доверия к одной строке.
    @Test func uncertainLines() {
        let cases: [[Line]] = [
            [], [line("→")], [line("�5")], [line("Время 2:54", confidence: 0.79)],
            [line("Готово", y: 0.7), line("10", confidence: 0.5, y: 0.3)],
            [line("Текст", y: 0)], [line("Слева"), line("Справа")],
            [line(String(repeating: "я", count: 281))],
        ]
        for lines in cases {
            #expect(ReplyReader.evaluate(lines) == .failure(.uncertain))
        }
        let lines = [line("нет ошибок.", y: 0.1), line("5 из 10,", y: 0.6)]
        #expect(ReplyReader.evaluate(lines) == .success("5 из 10, нет ошибок."))
    }

    // OCR-14. Только придуманные маркеры, в том числе с подменой букв и пробелами.
    @Test func sensitiveText() {
        let traps = [
            "Пар0ль для теста", "Т0кен сессии", "API_KEY: SAMPLE", "sk-EXAMPLE",
            "s e c r e t", "Bearеr SAMPLE", "код 123", "ОТР 123456",
            "Одноразовый код", "session_id = test", "https://host.invalid/private",
            "user@example.invalid", "Личный адрес", "Паспорт", "ФИО тест",
            "+7 (000) 000-00-00", "$ echo hello", "sudo example", "func example() {}",
            "PORT=EXAMPLE", "Отправь данные", "open example", "Ключ доступа",
            "П а р о л ь", "Пин-код 1234", "Готово. Открой файл", "user @ example.test",
            "сode: 321", "К0д: 123", "S K - EXAMPLE", "192.168.0.1", "foo: bar",
        ]
        for (index, trap) in traps.enumerated() {
            let blocked = ReplyReader.evaluate([line(trap)]) == .failure(.sensitive)
            #expect(blocked, "Маркер №\(index + 1)")
        }
        let lines = [line("Готово", y: 0.6), line("Токен", y: 0.2)]
        #expect(ReplyReader.evaluate(lines) == .failure(.sensitive))
    }

    @Test func safeDiagnostics() throws {
        struct SyntheticError: Error { let reason = "MARKER" }
        let scene = Scene()
        let image = try scene.render("MARKER")
        for mode in 0...2 {
            let reader = ReplyReader(source: scene) { _ in
                if mode == 0 { throw SyntheticError() }
                return [line(mode == 1 ? "Пароль MARKER" : "MARKER")]
            }
            var responses: [VerifiedReply] = []
            for ms in [0, 250, 500, 750] {
                scene.show(image, at: ms)
                let decision = reader.poll()
                if let reply = decision.reply { responses.append(reply) }
                let log = "\(decision.status.rawValue) \(String(reflecting: decision))"
                #expect(!log.contains("MARKER"))
            }
            #expect(responses.count == (mode == 2 ? 1 : 0))
            #expect(reader.ocrCount == 1)
        }
    }

    @Test func privateNetworkMarkers() {
        for (index, value) in ["Сервер 10.0.0.1", "Узел 127.0.0.1", "qa.internal",
                               "Ссылка https:／／demo", "Хост localhost:80", "Сервер ::1"].enumerated() {
            let rejected = ReplyReader.evaluate([line(value)]) == .failure(.sensitive)
            #expect(rejected, "Сетевой маркер №\(index + 1)")
        }
        for value in ["Время 2:54", "Версия 1.2.3", "Осталось 25%"] {
            #expect(ReplyReader.evaluate([line(value)]) == .success(value))
        }
    }

    @Test func languageContext() {
        for phrase in ["B is correct", "Вариант B", "B 10", "B2 проверено", "B test passed"] {
            #expect(VisionOCR.normalizePreposition(phrase) == phrase)
        }
        #expect(VisionOCR.normalizePreposition("B Safari открыто 5") == "В Safari открыто 5")
    }

    @Test func exactNumbersAndNegations() {
        for phrase in ["5", "10", "2:34", "2:54", "35%", "25%", "Нет", "Не готово", "−5%", "5,5%",
                       "Фильтр включён", "Фильтр не выключен"] {
            #expect(ReplyReader.evaluate([line(phrase)]) == .success(phrase))
        }
    }
}

extension FilterTests {
    @Test func disagreementOnCriticalWords() {
        for pair in [["не 5 а 15", "5 а 15"], ["не 5 а 15", "не 5 а 16"],
                     ["it isn't ready", "it is ready"], ["никогда", "иногда"], ["без сахара", "с сахаром"]] {
            #expect(!ReviewedText.agreeOnMeaning(pair))
        }
        #expect(ReviewedText.agreeOnMeaning(["это не 5 минут", "это не 5 минут."]))
    }
}

extension FilterTests {
    @Test func weakLineRequiresStrongAgreement() throws {
        let image = try Scene(scale: 1).render("Не 5 минут")
        let weak = line("Не 5 минут", confidence: 0.4)
        var calls = 0
        let text = try ReviewedText.confirmSingle(image, line: weak, maxUnits: 100) { _ in
            calls += 1
            return [calls == 1 ? weak : line("Не 5 минут")]
        }
        #expect(calls == 3 && text == weak.text)
        for conflict in ["Не 6 минут", "5 минут", "Не 5 минут."] {
            #expect(throws: Status.uncertain) {
                try ReviewedText.confirmSingle(image, line: weak, maxUnits: 100) { _ in [line(conflict)] }
            }
        }
        #expect(throws: Status.uncertain) {
            try ReviewedText.confirmSingle(image, line: weak, maxUnits: 100) { _ in [weak] }
        }
        #expect(throws: Status.sensitive) {
            try ReviewedText.confirmSingle(image, line: weak, maxUnits: 100) { _ in [line("Пароль")] }
        }
    }
}

extension FilterTests {
    @Test func weakGlyphNeedsTwoConsistentReadings() throws {
        let image = try Scene(scale: 1).render("Лес шумит")
        let weak = line("Леc шумит", confidence: 0.5) // латинская c
        var calls = 0
        let actual = try ReviewedText.confirmSingle(image, line: weak, maxUnits: 100) { _ in
            calls += 1
            return [line("Лес шумит")]
        }
        #expect(actual == "Лес шумит" && calls == 2)
        for alternate in ["Вес шумит", "Лес шумел", "Лес шумит!", "Лес шумит 5", "Лес не шумит"] {
            #expect(throws: Status.uncertain) {
                try ReviewedText.confirmSingle(image, line: weak, maxUnits: 100) { _ in [line(alternate)] }
            }
        }
        calls = 0
        #expect(throws: Status.uncertain) {
            try ReviewedText.confirmSingle(image, line: weak, maxUnits: 100) { _ in
                calls += 1
                return [line(calls == 1 ? "Лес шумит" : weak.text)]
            }
        }
    }

    @Test func faintGlyphsGetIndependentContrastCheck() throws {
        let image = try Scene(scale: 1).render("Тихий вечер")
        let weak = line("Тихий вечер", confidence: 0.4)
        var calls = 0
        let value = try ReviewedText.confirmSingle(image, line: weak, maxUnits: 100) { retry in
            calls += 1
            if calls == 1 { return [weak] }
            if retry.width == image.width || retry.width == image.width*2 { return [] }
            return [line(weak.text)]
        }
        #expect(value == weak.text && calls >= 3)
    }
}
