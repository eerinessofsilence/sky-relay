import Foundation
import CoreGraphics

/// Вход — только прозрачный слой ответов проверенного окна Skydive.
package struct Caption: Sendable {
    package enum Problem: String, Error {
        case multiple = "Несколько возможных ответов"
        case shape = "Не найдена плашка ответа"
        case edge = "Содержимое касается края"
        case foreground = "Недостаточный контраст"
        case outline = "Неоднозначная область"
    }
    package let reply: ReviewedText
    package let bounds: CGRect
    package let pattern: Int
    package let history: Set<Int>
    package let reusedOCR: Bool
    private var pixels: Data
    private let original: String?
    package func samePanel(as other: Caption) -> Bool {
        !pixels.isEmpty && bounds == other.bounds && pattern == other.pattern &&
            cropWidth == other.cropWidth && reply.text == other.reply.text && pixels == other.pixels
    }

    package func withoutPixels() -> Caption {
        var copy = self
        copy.pixels = Data()
        return copy
    }
    private let visible: Set<Int>

    package struct Batch: Sendable {
        package let captions: [Caption]
        package let rejected: [CGRect]
        package init(captions: [Caption], rejected: [CGRect] = []) {
            self.captions = captions
            self.rejected = rejected
        }
    }

    package static func column(image: CGImage, previous: [Caption] = [], cache: [Caption] = []) throws -> [Caption] {
        try scan(image: image, previous: previous, cache: cache).captions
    }

    // Пропускаем отдельный неразборчивый блок. Неопределённый источник,
    // пересечение областей и признаки секрета по-прежнему блокируют весь кадр.
    package static func scan(image: CGImage, previous: [Caption] = [], cache: [Caption] = [], oneColumn: Bool = false, scale: CGFloat = 2) throws -> Batch {
        var rejected = [CGRect]()
        let panels = try Overlay(image, scale: scale).panels(isolateEdges: !oneColumn, rejected: &rejected)
        guard panels.count + rejected.count <= 8 else { throw Problem.multiple }
        if oneColumn { try checkColumn(panels) }
        let patterns = Set(panels.map(\.pattern))
        var evidence = [String]()
        var result = [Caption]()
        for panel in readingOrder(panels) {
            guard !result.contains(where: { $0.bounds.intersects(panel.area) }),
                  !rejected.contains(where: { $0.intersects(panel.area) }) else { throw Problem.multiple }
            let old = (previous + cache + result).first(where: { $0.matches(panel) })
            do {
                let before = evidence.count
                let item = try Caption(panel, previous: old, patterns: oneColumn ? patterns : [panel.pattern]) {
                    evidence.append($0)
                }
                if evidence.count == before { evidence.append(item.reply.text) }
                result.append(item)
            } catch Status.uncertain {
                rejected.append(panel.area)
            }
        }
        if result.isEmpty && !rejected.isEmpty { throw Status.uncertain }
        if Privacy.suspect(evidence.joined(separator: " ")) ||
            Privacy.suspect(result.map(\.reply.text).joined(separator: " ")) {
            throw Status.sensitive
        }
        if oneColumn {
            guard rejected.isEmpty else { throw Status.uncertain }
            guard let last = result.last else { throw Problem.shape }
            if let prior = previous.last, patterns.subtracting(prior.visible).count > 1 { throw Problem.multiple }
            return Batch(captions: [last])
        }
        return Batch(captions: result, rejected: rejected)
    }

    // В одном кадре верхняя строка идёт первой. Базовая линия голого текста
    // может быть ниже края соседнего маркера. Абзац не объединяет соседние ряды.
    private static func readingOrder(_ panels: [Panel]) -> [Panel] {
        var rest = panels
        var ordered = [Panel]()
        while let top = rest.first {
            let boundary = top.area.minY + min(32, top.area.height * 0.6)
            let row = rest.prefix { $0.area.minY < boundary }
            ordered.append(contentsOf: row.sorted { $0.area.minX < $1.area.minX })
            rest.removeFirst(row.count)
        }
        return ordered
    }

    // Для одноразовой команды сохраняем однозначный выбор нижнего ответа.
    private static func checkColumn(_ panels: [Panel]) throws {
        guard let last = panels.last else { return }
        for (a,b) in zip(panels, panels.dropFirst()) {
            let aligned = min(abs(a.area.midX-last.area.midX), abs(a.area.minX-last.area.minX),
                              abs(a.area.maxX-last.area.maxX), abs(a.textLeft-last.textLeft)) <= 12
            guard a.area.maxY <= b.area.minY, aligned else { throw Problem.multiple }
        }
    }

    private func matches(_ panel: Panel) -> Bool {
        cropWidth == panel.crop.width && pixels == panel.pixels
    }

    package init(image: CGImage, previous: Caption? = nil) throws {
        let batch = try Self.scan(image: image, previous: previous.map { [$0] } ?? [], oneColumn: true)
        guard let last = batch.captions.last else { throw Problem.shape }
        self = last
    }

    private init(_ latest: Panel, previous: Caption?, patterns: Set<Int>, observe: (String) -> Void) throws {
        bounds = latest.area
        pattern = latest.pattern
        visible = patterns
        history = patterns.subtracting([pattern])
        pixels = latest.pixels
        if let previous, previous.matches(latest) {
            reply = previous.reply
            original = previous.original
            if let original { observe(original) }
            reusedOCR = true
        } else {
            var raw: String?
            reply = try ReviewedText(crop: latest.crop, maxLines: 24, maxUnits: 500) {
                raw = $0
                observe($0)
            }
            original = raw
            reusedOCR = false
        }
        cropWidth = latest.crop.width
    }
    private let cropWidth: Int
}

private struct Panel {
    let area: CGRect
    let textLeft: CGFloat
    let crop: CGImage
    let pixels: Data
    let pattern: Int
}

/// Выделяем связанные области по прозрачности. Фон может быть любого цвета.
/// В памяти остаются только нормализованные буквы выбранной реплики и отпечатки.
private struct Overlay {
    typealias Problem = Caption.Problem
    let w: Int, h: Int
    private let context: CGContext
    private let rgba: UnsafePointer<UInt8>

    private let factor: CGFloat
    init(_ image: CGImage, scale: CGFloat) throws {
        factor = min(2, max(0.5, scale / 2))
        w = image.width
        h = image.height
        guard w >= 50, h >= 24, w <= 8192, h <= 8192, w*h <= 20_000_000,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: 4*w, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { throw Status.unsafeRegion }
        context = ctx
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        rgba = UnsafePointer(data.assumingMemoryBound(to: UInt8.self))
    }

    func panels(isolateEdges: Bool, rejected: inout [CGRect]) throws -> [Panel] {
        defer { withExtendedLifetime(context) {} }
        var mask = [UInt8](repeating: 0, count: w*h)
        for i in mask.indices where rgba[4*i+3] >= 14 { mask[i] = 1 }
        var queue: [Int] = []
        var boxes: [CGRect] = [], glyphs: [CGRect] = []
        var clipped = [CGRect]()
        for seed in mask.indices where mask[seed] == 1 {
            queue.append(seed)
            mask[seed] = 2
            var x0 = w, x1 = -1, y0 = h, y1 = -1, count = 0
            while let i = queue.popLast() {
                let x = i % w, y = i / w
                x0 = min(x0,x); x1 = max(x1,x); y0 = min(y0,y); y1 = max(y1,y)
                count += 1
                if count > 2_000_000 { throw Problem.shape }
                if x > 0 && mask[i-1] == 1 { mask[i-1] = 2; queue.append(i-1) }
                if x+1 < w && mask[i+1] == 1 { mask[i+1] = 2; queue.append(i+1) }
                if y > 0 && mask[i-w] == 1 { mask[i-w] = 2; queue.append(i-w) }
                if y+1 < h && mask[i+w] == 1 { mask[i+w] = 2; queue.append(i+w) }
            }
            let width = x1-x0+1, height = y1-y0+1
            guard count >= 3 else { continue }
            let rect = CGRect(x:x0, y:y0, width:width, height:height)
            // Сплошной индикатор Skydive и прямые разделители не являются буквами.
            if width >= 30 && width < 52 && abs(width-height) <= 2 && count*10 > width*height*7,
               intactCorners(x0,y0,x1,y1) { continue }
            if width > 40 && height <= 3 && count >= width { continue }
            let background = CGFloat(width) >= 52*factor && CGFloat(height) >= 16*factor && count > width*height/2
            let clearance = min(x0,y0,w-1-x1,h-1-y1)
            // Целая скруглённая подложка может касаться границы. Сравнение
            // противоположных краёв отличает касание от срезанного скругления.
            if clearance < 2 && !(isolateEdges && background &&
                (clearance == 1 || intactCorners(x0, y0, x1, y1))) {
                guard isolateEdges, clipped.count < 24 else { throw Problem.edge }
                clipped.append(rect)
                continue
            }
            guard boxes.count < 24, glyphs.count < 1200 else { throw Problem.multiple }
            if background {
                guard width*height <= 2_000_000 else { throw Problem.shape }
                boxes.append(rect)
            } else if CGFloat(height) <= 130*max(1,factor), CGFloat(width) <= 140*max(1,factor), width < max(26, height*6),
                      height < max(32, width*14), count >= width*height/12 {
                glyphs.append(rect)
            }
        }
        // Только действительно пустой слой подтверждает исчезновение ответов.
        if boxes.isEmpty && glyphs.isEmpty && !mask.contains(2) { return [] }
        var loose = try textGroups(glyphs)
        var panels: [Panel] = []
        func append(_ area: CGRect, box: CGRect?) throws {
            do { panels.append(try normalize(area, box: box)) }
            catch Problem.edge where isolateEdges { clipped.append(area) }
            catch Problem.foreground where isolateEdges {
                rejected.append(area)
            }
        }
        for box in boxes {
            var area = box
            // Подсветка может занимать только одно слово в строке без подложки.
            for text in loose where box.insetBy(dx: -text.height, dy: 0).intersects(text)
                && abs(box.midY-text.midY) < text.height*0.6 && box.height < text.height*2.5 {
                area = area.union(text)
            }
            loose.removeAll { area.contains($0) }
            try append(area, box: box)
        }
        for area in loose {
            guard !panels.contains(where: { $0.area.intersects(area) }) else { throw Problem.multiple }
            try append(area, box: nil)
        }
        if !clipped.isEmpty {
            // Отбрасываем возможное продолжение повреждённой строки.
            // Независимый столбец на другой стороне окна остаётся доступным.
            panels.removeAll { panel in
                let remove = clipped.contains { fragment in
                    let gap = max(12, min(64, fragment.height * 1.5))
                    return panel.area.intersects(fragment.insetBy(dx: -max(100, gap*2), dy: -gap))
                }
                if remove { rejected.append(panel.area) }
                return remove
            }
            guard !panels.isEmpty else { throw Problem.edge }
            rejected.append(contentsOf: clipped)
        }
        if panels.isEmpty && !rejected.isEmpty { throw Problem.foreground }
        guard !panels.isEmpty else { throw Problem.shape }
        return panels.sorted { $0.area.minY < $1.area.minY }
    }

    private func intactCorners(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int) -> Bool {
        func filled(_ x: Int, _ y: Int) -> Bool { rgba[4*(y*w+x)+3] >= 14 }
        guard !filled(x0,y0), !filled(x1,y0), !filled(x0,y1), !filled(x1,y1) else { return false }
        if x0 == 0 || x1 == w-1 {
            let left = (y0...y1).filter { filled(x0,$0) }.count
            let right = (y0...y1).filter { filled(x1,$0) }.count
            guard abs(left-right) <= 2 else { return false }
        }
        if y0 == 0 || y1 == h-1 {
            let top = (x0...x1).filter { filled($0,y0) }.count
            let bottom = (x0...x1).filter { filled($0,y1) }.count
            guard abs(top-bottom) <= 2 else { return false }
        }
        return true
    }

    // Группируем буквы на прозрачном слое сначала в строки, затем в абзацы.
    private func textGroups(_ glyphs: [CGRect]) throws -> [CGRect] {
        var rows: [(box: CGRect, count: Int)] = []
        for glyph in glyphs.sorted(by: { $0.minX < $1.minX }) {
            if let j = rows.lastIndex(where: { row in
                let scale = max(12, row.box.height, glyph.height)
                return glyph.minX-row.box.maxX <= scale*1.6 &&
                    abs(glyph.midY-row.box.midY) <= scale*0.73
            }) {
                rows[j].box = rows[j].box.union(glyph)
                rows[j].count += 1
            } else { rows.append((glyph,1)) }
        }
        var result: [CGRect] = []
        var lastLine = CGRect.null
        for (box,n) in rows.sorted(by: { $0.box.minY < $1.box.minY }) {
            // Отдельная цифра может состоять из одного связного компонента.
            if n == 1 && (box.height < 12*factor || box.width < 3*factor ||
                          box.width > box.height*1.35 || box.height > box.width*6) { continue }
            guard box.height >= 8, box.width >= (n == 1 ? 3 : 12) else { throw Problem.shape }
            if let prior = result.last, box.minY >= lastLine.maxY,
               box.minY-lastLine.maxY < max(box.height,lastLine.height)*1.45,
               min(abs(prior.minX-box.minX),abs(prior.midX-box.midX),abs(prior.maxX-box.maxX)) <= box.height {
                result[result.count-1] = prior.union(box)
            } else { result.append(box) }
            lastLine = box
        }
        guard result.count <= 24 else { throw Problem.multiple }
        return result
    }

    private func contrast(_ i: Int, _ base: Int) -> UInt8 {
        var value: UInt8 = 0
        for c in 0..<4 {
            value = max(value, UInt8(abs(Int(rgba[i+c])-Int(rgba[base+c]))))
        }
        return value
    }

    private func normalize(_ area: CGRect, box: CGRect?) throws -> Panel {
        let x0 = Int(area.minX), y0 = Int(area.minY)
        let width = Int(area.width), height = Int(area.height)
        guard width*height <= 2_000_000 else { throw Problem.shape }
        var ink = [UInt8](repeating: 0, count: width*height)
        var left = width, right = -1, top = height, bottom = -1
        var peak: UInt8 = 0
        // Цвет проверяем на двух независимых полях подложки. Иначе буквы,
        // выступающие за край частичного маркера, выглядят как градиент.
        func differentMargins(_ y: Int) -> Bool {
            let start = 4*((y0+y)*w+x0)
            return contrast(start+4*(width/4), start+4*(3*width/4)) > 12
        }
        let ramp = box == area && differentMargins(4) && differentMargins(height-5)
        for y in 0..<height {
            let row = (y0+y)*w+x0
            var l = 0, r = -1
            var begin = 0, end = -1
            if let box, y+y0 >= Int(box.minY), y+y0 < Int(box.maxY) {
                begin = Int(box.minX)-x0
                end = Int(box.maxX)-x0-1
                l = begin
                r = end
                // На скруглении край может плавно переходить в прозрачность
                // на несколько пикселей. Выбираем цвет только из сплошной заливки.
                let inset = 4*(Int(box.midY)*w+Int(box.minX)+5)
                let floor = max(14, Int(rgba[inset+3])-5)
                while l <= r && rgba[4*(row+l)+3] < floor { l += 1 }
                while r >= l && rgba[4*(row+r)+3] < floor { r -= 1 }
                l += 2; r -= 2
                if r-l < 4 || y+y0 < Int(box.minY)+2 || y+y0 >= Int(box.maxY)-2 { r = -1 }
            }
            let base = (row+l)*4
            // Градиент на плашке. Оцениваем фон между полями строки и
            // вычитаем его только при заметной разнице цвета краёв.
            let finish = (row+r)*4
            let gradient = ramp && r > l && contrast(base, finish) > 18
            for x in 0..<width {
                let i = 4*(row+x)
                var value = rgba[i+3]
                if x >= begin && x <= end {
                    guard x >= l, x <= r else { continue }
                    if gradient {
                        value = 0
                        for channel in 0..<4 {
                            let a = Int(rgba[base+channel]), b = Int(rgba[finish+channel])
                            let estimate = a + (b-a)*(x-l)/(r-l)
                            value = max(value, UInt8(abs(Int(rgba[i+channel])-estimate)))
                        }
                    } else { value = contrast(i, base) }
                }
                guard value >= 14 else { continue }
                ink[y*width+x] = value
            }
        }
        // Внутри цветной плашки сплошная полоса маркера имеет одинаковую
        // заливку с обеих сторон. Сравниваем буквы с ней, а не с внешним фоном.
        if box != nil {
            var starts = [Range<Int>: (y: Int, base: Int, next: Int)]()
            for y in 0..<height {
                let row = y*width
                var x = 0
                while x < width {
                    if ink[row+x] == 0 { x += 1; continue }
                    let start = x
                    while x < width && ink[row+x] != 0 { x += 1 }
                    guard CGFloat(x-start) >= 36*factor else { continue }
                    let span = start..<x
                    let base = 4*((y0+y)*w+x0)
                    let color = base+4*start
                    guard span.allSatisfy({ contrast(color,base+4*$0) < 10 }) else { continue }
                    if let stripe = starts[span], contrast(color,stripe.base) < 10,
                       CGFloat(y-stripe.y) <= 150*max(1,factor) {
                        guard CGFloat(y-stripe.y) >= 12*factor else { continue }
                        for j in stripe.next...y {
                            let line = 4*((y0+j)*w+x0)
                            for k in span { ink[j*width+k] = contrast(line+4*k, stripe.base) }
                        }
                        starts[span] = (stripe.y,color,y+1)
                    } else { starts[span] = (y,color,y) }
                }
            }
        }
        for i in ink.indices where ink[i] >= 14 {
            let x = i % width, y = i / width
            peak = max(peak, ink[i])
            left = min(left,x); right = max(right,x); top = min(top,y); bottom = max(bottom,y)
        }
        guard peak >= 38, right >= left, bottom-top >= 7 else { throw Problem.foreground }
        if box == area && min(left, width-1-right, top, height-1-bottom) < 3 { throw Problem.edge }
        let tiny = right-left <= bottom-top+3 && bottom-top < 56
        let cw = tiny ? 80 : right-left+29, ch = tiny ? 80 : bottom-top+29
        let padX = (cw - (right-left+1))/2, padY = (ch - (bottom-top+1))/2
        guard cw*ch <= 2_000_000, let gray = CGContext(data: nil, width: cw, height: ch,
            bitsPerComponent: 8, bytesPerRow: cw, space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGImageAlphaInfo.none.rawValue), let data = gray.data else { throw Problem.shape }
        let output = data.assumingMemoryBound(to: UInt8.self)
        output.initialize(repeating: 255, count: cw*ch)
        var hash = Hasher()
        hash.combine(cw); hash.combine(ch)
        for y in top...bottom {
            for x in left...right {
                let normalized = UInt8(Int(ink[y*width+x])*255/Int(peak))
                output[(y-top+padY)*cw+x-left+padX] = 255-normalized
                hash.combine(normalized >= 128)
            }
        }
        guard let crop = gray.makeImage() else { throw Problem.shape }
        return Panel(area: area, textLeft: area.minX+CGFloat(left), crop: crop, pixels: Data(bytes: output, count: cw*ch),
                     pattern: hash.finalize())
    }
}
