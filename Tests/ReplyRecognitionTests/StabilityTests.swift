import Foundation
import Testing
import SyntheticFrames
@testable import ReplyRecognition

struct StabilityTests {
    // OCR-03, 07. Меняется только ввод. Время виртуальное, 4 кадра/с.
    @Test func unchangedForMinute() throws {
        let scene = Scene()
        let frames = try ["Черновик |", "Пароль 123456", " "].map { try scene.render("Готово", input: $0) }
        let reader = ReplyReader(source: scene) { image in
            #expect(image.width == 800 && image.height == 150)
            return [line("Готово")]
        }
        var accepted: [Int] = []
        for tick in 0...240 {
            scene.show(frames[tick % frames.count], at: tick * 250)
            if reader.poll().reply != nil { accepted.append(tick) }
        }
        #expect(accepted == [2])
        #expect(reader.ocrCount == 1)
    }

    // OCR-11. Только длительное подтверждённое исчезновение начинает новую реплику.
    @Test func confirmedBoundary() throws {
        let scene = Scene()
        let reader = ReplyReader(source: scene) { _ in [line("Снова")] }
        let answer = try scene.render("Снова")
        let blank = try scene.render("")
        var received: [VerifiedReply] = []
        for tick in 0...20 {
            let missing = [3, 7, 8, 9, 14, 15, 16].contains(tick)
            let absent = [3, 10, 11, 12, 14, 15, 16].contains(tick)
            scene.show(missing ? blank : answer, at: tick * 250, phase: absent ? .absent : .complete)
            if let reply = reader.poll().reply { received.append(reply) }
        }
        #expect(received.map(\.turn) == [1, 2])
        #expect(received.map(\.sequence) == [3, 20])
        #expect(received.map(\.text) == ["Снова", "Снова"])
    }

    @Test(arguments: [350, 500, 600])
    func replaceCandidate(delay: Int) throws {
        let scene = Scene()
        var values = ["Проверено 5", "Не проверено 10", "  Не  проверено\n10 "].makeIterator()
        let reader = ReplyReader(source: scene, stability: .milliseconds(delay)) { _ in
            [line(values.next() ?? "Лишний вызов")]
        }
        let a = try scene.render("А"), b = try scene.render("Б"), c = try scene.render("В")
        scene.show(a, at: 0)
        #expect(reader.poll().reply == nil)
        scene.show(b, at: 250)
        #expect(reader.poll().reply == nil)
        scene.show(c, at: 249 + delay)
        #expect(reader.poll().reply == nil)
        scene.show(c, at: 250 + delay)
        #expect(reader.poll().reply?.text == "Не проверено 10")
    }

    @Test func unreliableGap() throws {
        let scene = Scene()
        let reader = ReplyReader(source: scene) { _ in [line("Ответ")] }
        let image = try scene.render("Ответ")
        for (index, ms) in [0, 800, 1050, 1300, 1550, 1800].enumerated() {
            scene.show(image, at: ms, phase: index == 2 ? .ambiguous : .complete)
            let result = reader.poll()
            #expect((result.reply != nil) == (ms == 1800))
        }
    }
}
