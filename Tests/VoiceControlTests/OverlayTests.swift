import AppKit
import Testing
@testable import ReplyRecognition
@testable import SkydiveVoice

@Suite(.serialized) @MainActor struct OverlayTests {
    struct Label {
        var lines = ["Sound check."]
        var x = 180, y = 340
        var font = 32
        var color = NSColor.white
        var fill: NSColor? = nil
        var capsule = false
        var spacing = 14
        var panelWidth = 385
        var weight = NSFont.Weight.regular
        var width = 510
        var cornerRadius: CGFloat = 14
    }

    func layer(_ labels: [Label], arrow: Bool = false, highlight: Bool = false, gradient: Bool = false) throws -> CGImage {
        let c = try #require(CGContext(data: nil, width: 1400, height: 900, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: false)
        defer { NSGraphicsContext.restoreGraphicsState() }
        for label in labels {
            let step = label.font + label.spacing
            let rect = label.capsule ? CGRect(x: CGFloat(label.x), y: CGFloat(label.y)+0.4, width: CGFloat(label.panelWidth), height: 84) :
                CGRect(x: label.x, y: label.y, width: label.width, height: step * label.lines.count + 20)
            if let fill = label.fill {
                c.setFillColor(fill.cgColor)
                let radius: CGFloat = label.capsule ? 42 : label.cornerRadius
                c.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
                c.fillPath()
            }
            if gradient {
                let rgb = CGColorSpaceCreateDeviceRGB()
                let colors = [NSColor.blue.cgColor, NSColor.purple.cgColor] as CFArray
                let ramp = try #require(CGGradient(colorsSpace: rgb, colors: colors, locations: nil))
                c.saveGState()
                c.clip(to: rect)
                c.drawLinearGradient(ramp, start: CGPoint(x: rect.minX, y: rect.midY),
                                     end: CGPoint(x: rect.maxX, y: rect.midY), options: [])
                c.restoreGState()
            }
            if highlight {
                c.setFillColor(NSColor.yellow.withAlphaComponent(0.85).cgColor)
                c.fill(CGRect(x: label.x+12, y: label.y+8, width: 112, height: step))
            }
            for (i, line) in label.lines.enumerated() {
                (line as NSString).draw(at: CGPoint(x: label.x + 18, y: Int(rect.maxY) - 8 - step * (i+1)),
                    withAttributes: [.font: NSFont.systemFont(ofSize: CGFloat(label.font), weight: label.weight), .foregroundColor: label.color])
            }
        }
        if arrow {
            c.setLineWidth(4)
            c.setStrokeColor(NSColor.red.cgColor)
            c.addLines(between: [CGPoint(x: 900,y: 100),CGPoint(x: 730,y: 310),CGPoint(x: 765,y: 300)])
            c.strokePath()
            c.stroke(CGRect(x: 150,y: 70,width: 400,height: 2))
        }
        return try #require(c.makeImage())
    }

    var wrapped: Label {
        Label(lines: ["Кот спит Пёс бежит Лес", "шумит"], x: 285, y: 612, font: 40, spacing: 4, weight: .medium)
    }

    var column: [Label] {
        ["Кот спит", "Пёс бежит", "Лес шумит"].enumerated().map { i, text in
            Label(lines: [text], x: 303, y: 579 - 144*i, font: 40, color: .black, fill: .white,
                  capsule: true, panelWidth: [212,249,254][i], weight: .medium)
        }
    }

    @Test func wrappedRussianWithoutBackground() async throws {
        for size in [40, 38, 32, 44] {
            var label = wrapped
            label.font = size
            let image = try layer([label])
            let result = try await Task.detached { try Caption.column(image: image) }.value
            #expect(result.map(\.reply.text) == [wrapped.lines.joined(separator: " ")], "font \(size)")
        }
    }

    @Test func simultaneousRussianColumn() async throws {
        for (i, label) in column.enumerated() {
            let image = try layer([label])
            do {
                let single = try await read(image)
                #expect(single.reply.text == label.lines.first, "index \(i)")
            } catch {
                // Только синтетическая картинка из этого теста. Диагностика
                // позволяет отличить сбой сегментации от расхождений Vision.
                let details = try await Task.detached {
                    var rejected = [CGRect]()
                    let panels = try Overlay(image, scale: 2).panels(isolateEdges: false, rejected: &rejected)
                    var summary = "panels=\(panels.count), rejected=\(rejected.count)"
                    if let crop = panels.first?.crop, let region = ReplyRegion(crop) {
                        for mode in [true, false] {
                            let lines = try VisionOCR.read(region.image, correction: mode)
                            summary += " correction=\(mode) \(lines.map { ($0.text, $0.confidence) })"
                        }
                    }
                    return summary
                }.value
                Issue.record("index \(i), \(error), \(details)")
            }
        }
        let first = try await read(layer([column[0]]))
        let image = try layer(column)
        let result = try await Task.detached { try Caption.column(image: image, previous: [first]) }.value
        #expect(result.map(\.reply.text) == column.flatMap(\.lines))
        #expect(result.map(\.reusedOCR) == [true, false, false])
        let fresh = try await Task.detached { try Caption.column(image: image) }.value
        #expect(fresh.map(\.reply.text) == column.flatMap(\.lines))
    }

    @Test func movementFlickerAndRetiredQueue() async throws {
        let image = try layer(column)
        let moved = try layer(column.map { label in
            var copy = label
            copy.y += 20
            return copy
        })
        let a = try await Task.detached { try Caption.column(image: image) }.value
        let b = try await Task.detached { try Caption.column(image: moved, cache: a) }.value
        try #require(a.count == 3 && b.count == 3)
        #expect(b.map(\.reusedOCR) == [true, true, true])
        let queue = CaptionQueue()
        #expect(queue.observe(a, at: .zero) == nil)
        let item = queue.observe(b, at: .milliseconds(850))
        let first = try #require(item)
        #expect(first.caption.reply.text == a[0].reply.text)
        queue.delivered(first)
        // Две ожидающие плашки сняли до начала отправки.
        #expect(queue.observe([a[0]], at: .milliseconds(900)) == nil)
        #expect(queue.observe([], at: .milliseconds(930)) == nil)
        #expect(queue.observe([a[0]], at: .seconds(1)) == nil)
        queue.invalidate()
        #expect(queue.observe([b[0]], at: .seconds(2)) == nil)
        #expect(queue.observe([a[0]], at: .seconds(60)) == nil)
    }

    @Test func unsafeOrAmbiguousColumn() async throws {
        let separate = try layer([column[0], Label(x: 720, y: 350)])
        await #expect(throws: Caption.Problem.multiple) { _ = try await read(separate) }
        let both = try await Task.detached { try Caption.column(image: separate) }.value
        #expect(both.map(\.reply.text) == ["Кот спит", "Sound check."])
        let images = try [layer([column[0], Label(lines: ["Пароль 123456. "], x: 303, y: 350, fill: .blue)]),
                          layer([column[0], Label(lines: ["Weekly limit · 83% left."], x: 303, y: 350, fill: .blue)])]
        for image in images {
            await #expect(throws: (any Error).self) {
                _ = try await Task.detached { try Caption.column(image: image) }.value
            }
        }
    }

    @Test func fractionalCapsuleAndMixedStack() async throws {
        let white = Label(y: 620, color: .black, fill: .white, capsule: true)
        let single = try await read(layer([white]))
        #expect(single.reply.text == "Sound check.")
        let labels = [Label(lines: ["A different line."], x: 188, y: 780), white,
                      Label(lines: ["Blue label."], y: 450, fill: .blue, capsule: true),
                      Label(lines: ["Проверка."], y: 275, color: .black, fill: .yellow),
                      Label(lines: ["Last reply!"], y: 100, fill: .darkGray, capsule: true)]
        let stack = try await read(layer(labels))
        #expect(stack.history.count == 4 && stack.reply.text == "Last reply!")
    }

    @Test func partialHighlight() async throws {
        for fill in [NSColor.white, nil] {
            let image = try layer([Label(color: .black, fill: fill)], highlight: true)
            let caption = try await read(image)
            #expect(caption.reply.text == "Sound check.", "background = \(fill != nil)")
        }
    }

    @Test func simultaneousChanges() async throws {
        let base = Label(x: 500, y: 60, fill: .blue)
        let previous = try await read(layer([base]))
        let changed = try layer([base, Label(lines: ["First update."], y: 300),
                                 Label(lines: ["Second update."], y: 480)])
        await #expect(throws: Caption.Problem.multiple) { _ = try await read(changed, after: previous) }
    }

    private func read(_ image: CGImage, after old: Caption? = nil) async throws -> Caption {
        try await Task.detached { try Caption(image: image, previous: old) }.value
    }

    @Test func styles() async throws {
        for label in [Label(), Label(font: 22, color: .black), Label(font: 46, color: .systemBlue),
                      Label(color: .yellow, fill: .blue), Label(fill: .red),
                      Label(color: .systemPurple, fill: .yellow.withAlphaComponent(0.65)),
                      Label(color: .black, fill: .cyan.withAlphaComponent(0.18))] {
            let caption = try await read(layer([label], arrow: true))
            #expect(caption.reply.text == "Sound check.")
        }
    }

    @Test func linesAndNumbers() async throws {
        let lines = ["Выбрано 5 записей.", "Не выбрано 10.", "Фильтр применён.", "Проверка завершена."]
        for fill in [nil, NSColor.blue] {
            let caption = try await read(layer([Label(lines: lines, font: 30, fill: fill)]))
            #expect(caption.reply.text == lines.joined(separator: " "))
        }
    }

    @Test func onceRejectsSecondColumnAfterAttachment() async throws {
        let old = Label(x: 600, y: 100, fill: .blue)
        let new = Label(lines: ["Новый ответ."], x: 80, y: 600, color: .red)
        let first = try await read(layer([old]))
        let changed = try layer([new, old])
        await #expect(throws: Caption.Problem.multiple) { _ = try await self.read(changed, after: first) }
        let batch = try await Task.detached { try Caption.scan(image: changed) }.value
        #expect(batch.captions.map(\.reply.text) == ["Новый ответ.", "Sound check."])
    }

    @Test func ambiguousOrSensitive() async throws {
        for labels in [[Label(x: 20),Label(x: 720)], [Label(lines: ["Пароль 123456."])],
                       [Label(x: -22)], [Label(lines: ["Weekly limit · 83% left."])], []] {
            let image = try layer(labels, arrow: true)
            await #expect(throws: (any Error).self) { _ = try await read(image) }
        }
    }
}

extension OverlayTests {
    var longLines: [String] {
        ["Сегодня в лесу тихо.", "На тропинке лежит снег.", "Кот спит у окна.", "Пёс бежит по тропинке.",
                     "Лес шумит.", "За рекой видны дома.", "Утром было прохладно.", "Сейчас светит солнце.",
                     "До станции не 5 минут.", "Осталось 10 минут.", "На берегу сидит кот.", "Вдали шумит река.",
                     "Воздух чистый и свежий.", "В лесу поют птицы.", "Прогулка завершена."]
    }

    @Test func longRussianReply() async throws {
        let lines = longLines
        for fill in [nil, NSColor.darkGray] {
            let image = try layer([Label(lines: lines, y: 90, font: 32, fill: fill, spacing: 5)])
            let found = try await Task.detached { try Caption.column(image: image) }.value
            #expect(found.map(\.reply.text) == [lines.joined(separator: " ")])
        }
    }

    @Test func isolatedEdgeDoesNotMuteColumn() async throws {
        let clipped = Label(lines: ["Старая надпись."], x: -105, y: 750, fill: .blue)
        let image = try layer([clipped, column[0]])
        let found = try await Task.detached { try Caption.column(image: image) }.value
        #expect(found.map(\.reply.text) == ["Кот спит"])
        let unsafe = try layer([clipped])
        await #expect(throws: Caption.Problem.edge) { _ = try await Task.detached { try Caption.column(image: unsafe) }.value }
    }

    @Test func flushBackgroundAndCroppedText() async throws {
        var label = column[0]
        for x in [0, 1, 1400-label.panelWidth] {
            label.x = x
            let image = try layer([label])
            let result = try await Task.detached { try Caption.column(image: image) }.value
            #expect(result.map(\.reply.text) == label.lines)
        }
        label.x = -28
        let clipped = try layer([label])
        await #expect(throws: Caption.Problem.edge) { _ = try await Task.detached { try Caption.column(image: clipped) }.value }
    }

    @Test func reattachAfterConfirmedBlankAllowsSameText() async throws {
        let caption = try await read(layer([column[0]]))
        let queue = CaptionQueue()
        #expect(queue.observe([caption], at: .zero) == nil)
        let first = try #require(queue.observe([caption], at: .seconds(1)))
        queue.delivered(first)
        queue.detach()
        #expect(queue.observe([], at: .zero) == nil)
        #expect(queue.observe([], at: .milliseconds(210)) == nil)
        #expect(queue.observe([caption], at: .seconds(1)) == nil)
        #expect(queue.observe([caption], at: .seconds(2)) != nil)
    }
}

extension OverlayTests {
    @Test func indentedMixedStyles() async throws {
        let labels = [column[0], Label(lines: ["Sound check."], x: 336, y: 375, font: 36, fill: .blue),
                      Label(lines: ["Лес шумит"], x: 306, y: 210, font: 38)]
        let image = try layer(labels)
        let captions = try await Task.detached { try Caption.column(image: image) }.value
        #expect(captions.map(\.reply.text) == labels.flatMap(\.lines))
    }
}

extension OverlayTests {
    // Независимые надписи на прозрачном синтетическом слое. Размеры в пикселях.
    var spread: [Label] {
        let plain = Label(lines: ["Вечером было тепло"], x: 200, y: 752, font: 40, weight: .medium)
        let marker = Label(lines: ["Утром шёл дождь"], x: 716, y: 760, font: 40,
                           color: .black, fill: .yellow.withAlphaComponent(0.85), spacing: 12,
                           weight: .medium, width: 434, cornerRadius: 0)
        let bubbles = column.map { item in
            var label = item
            label.x = 36
            label.fill = .black
            label.color = .white
            return label
        }
        let paragraph = Label(lines: [
            "Сегодня в лесу тихо. На тропинке лежит снег.",
            "За рекой видны дома. Утром было прохладно.",
            "До станции не 5 минут. Осталось 10 минут.",
            "На берегу сидит кот. Вдали шумит река.",
            "В лесу поют птицы. Прогулка завершена."
        ], x: 460, y: 244, font: 32, fill: .black, spacing: 13, weight: .medium, width: 890)
        return [plain, marker, bubbles[0], bubbles[1], paragraph, bubbles[2]]
    }

    @Test func horizontalMarkerAndBlackPanels() async throws {
        let scene = spread
        let image = try layer(scene)
        let result = try await Task.detached { try Caption.column(image: image) }.value
        #expect(result.map(\.reply.text) == scene.map { $0.lines.joined(separator: " ") })
        await #expect(throws: Caption.Problem.multiple) { _ = try await read(image) }
    }

    @Test func numbersAndNegationInIndependentBlocks() async throws {
        for fill in [nil, NSColor.black, NSColor.yellow] {
            let text = "Осталось не 5, а 15 минут"
            let labels = [spread[1], Label(lines: [text], x: 34, y: 321, font: 36,
                                         color: fill == .yellow ? .black : .white, fill: fill, weight: .medium)]
            let image = try layer(labels)
            let result = try await Task.detached { try Caption.column(image: image) }.value
            #expect(result.map(\.reply.text) == [labels[0].lines[0], text])
        }
    }

    @Test func unusableIndependentPanelDoesNotMuteOtherSide() async throws {
        let blank = Label(lines: [""], x: 20, y: 740, fill: .black)
        let image = try layer([blank, spread[1]])
        let result = try await Task.detached { try Caption.column(image: image) }.value
        #expect(result.map(\.reply.text) == spread[1].lines)
    }
}

extension OverlayTests {
    @Test func rejectedRegionDoesNotCreateReplayOrBlockNeighbor() async throws {
        let labels = [spread[0], spread[1]]
        let good = try layer(labels)
        let blank = Label(lines: [""], x: 200, y: 752, fill: .black)
        let partial = try layer([blank, labels[1]])
        let (full, degraded) = try await Task.detached {
            try (Caption.scan(image: good), Caption.scan(image: partial))
        }.value
        try #require(full.captions.count == 2 && degraded.rejected.count == 1)
        let q = CaptionQueue()
        #expect(q.observe(full.captions, at: .zero) == nil)
        let first = try #require(q.observe(full.captions, at: .seconds(1)))
        q.delivered(first)
        let next = try #require(q.observe(degraded.captions, at: .seconds(2), rejected: degraded.rejected))
        #expect(next.caption.reply.text == labels[1].lines[0])
        q.delivered(next)
        #expect(q.observe(degraded.captions, at: .seconds(3), rejected: degraded.rejected) == nil)
        #expect(q.observe(full.captions, at: .seconds(5)) == nil)
        #expect(q.observe(full.captions, at: .seconds(7)) == nil)
    }

    @Test func privacyAcrossSeparatePositions() async throws {
        let image = try layer([Label(lines: ["API"], x: 30, y: 400, fill: .blue),
                               Label(lines: ["key"], x: 770, y: 400, fill: .black)])
        await #expect(throws: Status.sensitive) {
            _ = try await Task.detached { try Caption.scan(image: image) }.value
        }
    }

    @Test func partialReadSkipsOverlongPanel() async throws {
        let text = Array(repeating: "До станции осталось десять минут.", count: 17)
        let oversized = Label(lines: text, x: 20, y: 40, font: 25, fill: .black, spacing: 9)
        let image = try layer([oversized, spread[1]])
        let batch = try await Task.detached { try Caption.scan(image: image) }.value
        #expect(batch.rejected.count == 1)
        #expect(batch.captions.map(\.reply.text) == spread[1].lines)
    }
}

extension OverlayTests {
    @Test func isolatedClippingOnTheSameRow() async throws {
        let cut = Label(lines: ["Проверка слева."], x: -75, y: 756, fill: .darkGray)
        let image = try layer([cut, spread[1]])
        let batch = try await Task.detached { try Caption.scan(image: image) }.value
        #expect(!batch.rejected.isEmpty && batch.captions.map(\.reply.text) == spread[1].lines)
    }
}

extension OverlayTests {
    @Test func auditOnceMustCheckAllPanels() async throws {
        let image = try layer([Label(lines: ["API"], y: 680, fill: .black),
                               Label(lines: ["key"], y: 180, fill: .black)])
        await #expect(throws: Status.sensitive) { _ = try await self.read(image) }
    }

    @Test func auditDigitWithoutBox() async throws {
        let image = try layer([Label(lines: ["5"], font: 40)])
        let batch = try await Task.detached { try Caption.scan(image: image) }.value
        #expect(batch.captions.map(\.reply.text) == ["5"])
    }

    @Test func auditReattachDuringRejectedActivePanel() async throws {
        let a = try await read(layer([column[0]])), b = try await read(layer([column[1]]))
        let q = CaptionQueue()
        _ = q.observe([a], at: .zero)
        q.delivered(try #require(q.observe([a], at: .seconds(1))))
        q.detach()
        _ = q.observe([b], at: .zero, rejected: [a.bounds])
        _ = q.observe([b], at: .seconds(2), rejected: [a.bounds])
        #expect(!q.canReplacePlayback)
        q.detach()
        _ = q.observe([a,b], at: .zero)
        #expect(q.observe([a,b], at: .seconds(2))?.caption.reply.text == b.reply.text)
    }
}

extension OverlayTests {
    @Test func gradientDecorationAndScale() async throws {
        for scale in [1.0, 1.5, 2.0] {
            let image = try layer([Label(font: 30)], arrow: true, gradient: true)
            let batch = try await Task.detached { try Caption.scan(image: image, scale: scale) }.value
            #expect(batch.captions.map(\.reply.text) == ["Sound check."])
        }
    }

    @Test func initialFrameAndLatestPolicy() async throws {
        let image = try layer(column)
        let c = try await Task.detached { try Caption.column(image: image) }.value
        try #require(c.count == 3)
        let q = CaptionQueue(newOnly: true)
        #expect(q.observe([c[0]], at: .zero) == nil)
        #expect(q.observe([c[0]], at: .seconds(1)) == nil)
        #expect(q.observe(c, at: .seconds(2)) == nil)
        #expect(q.observe(c, at: .seconds(3))?.caption.reply.text == c[1].reply.text)
        let latest = CaptionQueue(newOnly: true, latestOnly: true)
        latest.emptyBaseline()
        #expect(latest.observe(c, at: .zero) == nil)
        let last = try #require(latest.observe(c, at: .seconds(1)))
        #expect(last.caption.reply.text == c[2].reply.text)
        latest.delivered(last)
        #expect(latest.observe(c, at: .seconds(2)) == nil)
    }

    @Test func changingDraftDoesNotStarveStableNeighbor() async throws {
        let image = try layer(column)
        var labels = column
        labels[0].lines = ["Пёс спит"]
        let other = try layer(labels)
        let a = try await Task.detached { try Caption.column(image: image) }.value
        let b = try await Task.detached { try Caption.column(image: other, previous: a) }.value
        try #require(a.count == 3 && b.count == 3)
        #expect(b[1].reusedOCR && b[2].reusedOCR)
        #expect(a[1].samePanel(as: b[1]) && !a[0].samePanel(as: b[0]))
        #expect(!a[1].withoutPixels().samePanel(as: b[1]))
        let queue = CaptionQueue()
        for i in 0...5 {
            #expect(queue.observe(i.isMultiple(of: 2) ? a : b, at: .milliseconds(i * 200)) == nil)
        }
        let ready = try #require(queue.observe(a, at: .milliseconds(1200)))
        #expect(ready.caption.reply.text == a[1].reply.text)
    }
}
