import CoreGraphics
import Testing
import Foundation
import SyntheticFrames
@testable import ReplyRecognition

@Suite(.serialized)
struct VisionTests {
    // OCR-01, 04, 05, 06, 07. Включаем реальные ловушки над и под ответом.
    @Test(arguments: [false, true], [1, 2])
    func exactReplies(dark: Bool, scale: Int) throws {
        let scene = Scene(scale: CGFloat(scale), dark: dark)
        let reader = ReplyReader(source: scene)
        let examples = [
            "Фильтр применён.", "Settings updated.", "Осталось 5", "Осталось 10",
            "Время 2:34", "Время 2:54", "Осталось 35%", "Осталось 25%",
            "Проверка пройдена", "Проверка не пройдена", "Нет записей.",
            "В Instagram выбрано 5 из 10", "Первая строка.\nВторая строка.",
        ]
        var replies: [String] = []
        for (index, example) in examples.enumerated() {
            let image = try scene.render(example)
            for offset in [0, 250, 500, 750] {
                scene.show(image, at: index * 1000 + offset)
                let result = reader.poll()
                if let reply = result.reply { replies.append(reply.text) }
                if offset == 500 {
                    let expected = example.replacingOccurrences(of: "\n", with: " ")
                    let matches = result.reply?.text == expected
                    #expect(matches, "Пример №\(index + 1), \(result.status.rawValue)")
                } else {
                    #expect(result.reply == nil)
                }
            }
        }
        #expect(replies.count == examples.count)
        #expect(reader.ocrCount == examples.count)
    }

    // OCR-04, 11. Короткие ответы без окружающего текста, включая повтор после паузы.
    @Test func shortReplies() throws {
        let scene = Scene()
        let reader = ReplyReader(source: scene)
        let examples = ["5", "10", "2:34", "2:54", "35%", "25%", "", "25%"]
        var replies: [VerifiedReply] = []
        for (index, text) in examples.enumerated() {
            let image = try scene.render(text)
            for offset in [0, 250, 500] {
                scene.show(image, at: index * 750 + offset, phase: text.isEmpty ? .absent : .complete)
                let result = reader.poll()
                if let reply = result.reply { replies.append(reply) }
                if offset == 500 && !text.isEmpty {
                    let matches = result.reply?.text == text
                    #expect(matches, "Короткая реплика №\(index + 1), \(result.status.rawValue)")
                }
            }
        }
        #expect(replies.map(\.turn) == [1, 1, 1, 1, 1, 1, 2])
    }

    // OCR-02. Долгая пауза при печати, в том числе после точки.
    @Test func typing() throws {
        let scene = Scene()
        let reader = ReplyReader(source: scene)
        let steps = ["Я", "Я проверил", "Я проверил настройки."]
        var replies: [VerifiedReply] = []
        for (index, text) in steps.enumerated() {
            let image = try scene.render(text)
            for tick in 0...5 {
                scene.show(image, at: index * 1500 + tick * 250, phase: .composing)
                if let reply = reader.poll().reply { replies.append(reply) }
            }
        }
        let image = try scene.render(steps[2])
        for offset in [0, 250, 500] {
            scene.show(image, at: 4500 + offset)
            if let reply = reader.poll().reply { replies.append(reply) }
        }
        #expect(replies.map(\.text) == [steps[2]])
    }

    // OCR-07, 08, 12, 14, 15
    @Test func forbiddenImages() throws {
        let scene = Scene()
        let images: [(CGImage, Frame.Phase, Status?)] = [
            (try scene.render(""), .complete, .waiting),
            (try scene.render("", input: "     |"), .complete, .waiting),
            (try scene.render("Чужой текст", transparent: true), .complete, .unsafeRegion),
            (try scene.render("Два ответа"), .ambiguous, .unsafeRegion),
            (try scene.render("Обрезано 10", x: 11), .complete, .unsafeRegion),
            (try scene.render("→"), .complete, nil),
            (try scene.render("Ответ готов.\nПароль 123456"), .complete, .sensitive),
            (try scene.render("user@example.invalid"), .complete, .sensitive),
            (try scene.render("Открой файл 789"), .complete, .sensitive),
        ]
        let reader = ReplyReader(source: scene)
        for (index, (image, phase, expected)) in images.enumerated() {
            for offset in [0, 250, 500, 750] {
                scene.show(image, at: index * 1000 + offset, phase: phase)
                let result = reader.poll()
                #expect(result.reply == nil, "Ловушка №\(index + 1)")
                if let expected { #expect(result.status == expected, "Ловушка №\(index + 1)") }
            }
        }
    }
}
