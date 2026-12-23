import Foundation
import Testing
@testable import SkydiveVoice

struct CaptionCompletionTests {
    private let box = CGRect(x: 40, y: 40, width: 410, height: 84)

    @Test func noPeriodAndLatePunctuation() {
        for text in ["Проверка завершена", "Sound check", "Осталось 5", "Ready", "Готово на 35%"] {
            var gate = CaptionGate(hopeOnly: false)
            #expect(gate.ready(text, bounds: box, at: .zero) == false)
            #expect(gate.ready(text, bounds: box, at: .milliseconds(719)) == false)
            #expect(gate.ready(text, bounds: box, at: .milliseconds(720)) == true)
            #expect(gate.ready(text, bounds: box, at: .seconds(1)) == false)
            #expect(gate.ready(text + ".", bounds: box, at: .seconds(2)) == false)
            #expect(gate.ready(text + ".", bounds: box, at: .seconds(3)) == false)
        }
    }

    @Test func slowGenerationAndRewrites() {
        var gate = CaptionGate(hopeOnly: false)
        let frames = [(0,"Выбрано"), (600,"Выбрано 5"), (1600,"Выбрано 5"),
                      (1700,"Выбрано 5."), (2400,"Выбрано 5."),
                      (2500,"Выбрано 5. Осталось"), (3600,"Выбрано 5. Осталось"),
                      (3700,"Выбрано 5. Осталось 10"), (5000,"Выбрано 5. Осталось 10"),
                      (5100,"Выбрано 5. Осталось 12")]
        for (ms,text) in frames {
            #expect(gate.ready(text, bounds: box, at: .milliseconds(ms)) == false)
        }
        #expect(gate.ready(frames.last!.1, bounds: box, at: .seconds(8)) == true)
    }

    @Test func incompleteStaysSilent() {
        for text in ["Wait...", "Wait…", "Wait..", "Пример:", "Проверка не",
                     "Ready and", "Итак,", "Ввод |", "Ready —", "Проверка (пока"] {
            var gate = CaptionGate(hopeOnly: false)
            #expect(gate.ready(text, bounds: box, at: .zero) == false)
            #expect(gate.ready(text, bounds: box, at: .seconds(6)) == false)
        }
    }
}

extension CaptionCompletionTests {
    @Test func completeParagraphAfterDraft() {
        var gate = CaptionGate(hopeOnly: false)
        let draft = "В лесу сегодня тихо, вдали видны деревья, а на тропинке"
        let paragraph = draft + " лежит снег. До станции осталось не пять, а десять минут."
        #expect(gate.ready(draft, bounds: box, at: .zero) == false)
        #expect(gate.ready(paragraph, bounds: box, at: .milliseconds(900)) == false)
        #expect(gate.ready(paragraph, bounds: box, at: .milliseconds(1120)) == false)
        #expect(gate.ready(paragraph, bounds: box, at: .milliseconds(1390)) == true)
    }
}
