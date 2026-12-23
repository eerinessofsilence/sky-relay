import Foundation
import Testing
import SyntheticFrames
@testable import ReplyRecognition

func line(_ text: String, confidence: Float = 1, y: CGFloat = 0.4) -> Line {
    Line(text: text, confidence: confidence, box: CGRect(x: 0.05, y: y, width: 0.8, height: 0.2))
}

struct SourceTests {
    // OCR-08, 09. Возврат к старым координатам не восстанавливает привязку.
    @Test func lostWindow() throws {
        let changes: [(inout Window) -> Void] = [
            { $0.pid += 1 }, { $0.id += 1 }, { $0.display += 1 }, { $0.scale *= 2 },
            { $0.generation += 1 }, { $0.bounds.origin.x += 1 }, { $0.bounds.size.width += 1 },
            { $0.version = "next" }, { $0.bundleID = "other" }, { $0.visible = false },
            { $0.replies.removeAll() }, { $0.replies.append($0.input) },
            { $0.replies = [$0.input] }, { $0.replies[0].origin.y = -10 },
        ]
        let scene = Scene()
        let image = try scene.render("Тест")
        for change in changes {
            scene.state.windows = [scene.window]
            let reader = ReplyReader(source: scene) { _ in [line("Ответ")] }
            scene.show(image, at: 0)
            #expect(reader.poll().status == .waiting)
            change(&scene.state.windows[0])
            scene.show(image, at: 500)
            #expect(reader.poll().status == .stopped)
            scene.state.windows = [scene.window]
            scene.show(image, at: 1000)
            #expect(reader.poll().status == .stopped)
        }
    }

    @Test func selection() {
        let target = Scene().window
        var foreign = target
        foreign.bundleID = "other"
        #expect(Window.select([foreign, target]) == target)
        #expect(Window.select([foreign]) == nil)
        #expect(Window.select([target, target]) == nil)
        #expect(Window.select([]) == nil)
        for invalid in [CGRect.zero, target.input, target.bounds] {
            var candidate = target
            candidate.replies = [invalid]
            #expect(Window.select([candidate]) == nil)
        }
    }

    @Test func mismatchedFrame() throws {
        let scene = Scene()
        let image = try scene.render("Тест")
        let changes: [(inout Frame) -> Void] = [
            { $0.window.pid += 1 }, { $0.window.generation += 1 },
            { $0.session = Scene().session },
        ]
        for change in changes {
            let reader = ReplyReader(source: scene)
            scene.show(image, at: 0)
            change(&scene.frame!)
            #expect(reader.poll().status == .stopped)
            #expect(reader.ocrCount == 0)
        }
        let reader = ReplyReader(source: scene)
        scene.show(try Scene(scale: 2).render("Тест"), at: 0)
        #expect(reader.poll().status == .unsafeRegion)
        #expect(reader.ocrCount == 0)
    }

    // OCR-10, 13. Меняем независимый снимок во время второго OCR.
    @Test func invalidatedDuringRecognition() throws {
        let changes: [(inout SourceState) -> Void] = [
            { $0.windows.removeAll() }, { $0.windows[0].id += 1 },
            { $0.session = nil }, { $0.session = Scene().session },
            { $0.now = .seconds(120) }, { $0.latest += 1 }, { $0.now += .seconds(1) },
        ]
        for change in changes {
            let scene = Scene()
            let reader = ReplyReader(source: scene) { _ in
                if scene.state.latest == 2 { change(&scene.state) }
                return [line("Ответ")]
            }
            scene.show(try scene.render("Тест"), at: 0)
            #expect(reader.poll().status == .waiting)
            scene.show(try scene.render("Тест."), at: 500)
            let result = reader.poll()
            #expect(reader.ocrCount == 2)
            #expect(result.reply == nil)
            #expect(result.status == .stopped || result.status == .stale)
        }
    }

    @Test func staleOrSkipped() throws {
        let scene = Scene()
        let reader = ReplyReader(source: scene) { _ in [line("Готово")] }
        let image = try scene.render("Тест")
        scene.show(image, at: 0)
        #expect(reader.poll().status == .waiting)
        #expect(reader.poll().status == .stale)
        scene.show(image, at: 500)
        scene.state.latest += 1
        #expect(reader.poll().status == .stale)
        scene.show(image, at: 750)
        scene.state.now = .seconds(2)
        #expect(reader.poll().status == .stale)
        scene.show(image, at: 2200)
        scene.state.now = .milliseconds(2100)
        #expect(reader.poll().status == .stale)
        scene.show(image, at: 2500)
        #expect(reader.poll().status == .waiting)
        scene.show(image, at: 2300)
        #expect(reader.poll().status == .stale)
        scene.show(image, at: 4000)
        #expect(reader.poll().status == .waiting)
        reader.stop()
        #expect(reader.poll().status == .stopped)
    }
}
