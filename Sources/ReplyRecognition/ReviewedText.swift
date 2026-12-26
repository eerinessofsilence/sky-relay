import CoreGraphics
import Foundation

/// Один указанный пользователем законченный ответ. Сравнение выполняется в памяти.
package struct ReviewedText: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    package let text: String
    package var description: String { "Текст скрыт" }
    package var debugDescription: String { description }

    package init(crop: CGImage, maxLines: Int = 3, maxUnits: Int = 280, observe: (String) -> Void = { _ in }) throws {
        guard !Thread.isMainThread, crop.width > 15, crop.height > 15,
              crop.width * crop.height <= 2_000_000,
              let region = ReplyRegion(crop), !region.blank else { throw Status.unsafeRegion }
        let lines = try VisionOCR.read(region.image)
        let value: String
        do {
            value = try ReplyReader.evaluate(lines, maxLines: maxLines, maxUnits: maxUnits).get()
        } catch Status.uncertain {
            let original = lines.sorted { $0.box.maxY > $1.box.maxY }.map(\.text).joined(separator: " ")
            observe(original)
            guard !Privacy.suspect(original) else { throw Status.sensitive }
            guard original.utf16.count <= maxUnits else { throw Status.uncertain }
            if lines.count == 1, lines[0].confidence < 0.8,
               lines[0].box.minX > 0, lines[0].box.minY > 0,
               lines[0].box.maxX < 1, lines[0].box.maxY < 1 {
                value = try Self.confirmSingle(region.image, line: lines[0], maxUnits: maxUnits)
            } else {
                let retry = try Self.recheckRows(region.image, lines: lines, maxLines: maxLines)
                value = try ReplyReader.evaluate(retry, maxLines: maxLines, maxUnits: maxUnits).get()
            }
        }
        let lower = value.lowercased()
        guard !["listening", "weekly limit", "daily limit", "usage limit", "control computer",
                "слушаю", "недельный лимит", "осталось лимита"].contains(where: lower.hasPrefix)
        else { throw Status.unsafeRegion }
        text = value
    }

    // На разных версиях Vision один и тот же короткий текст может иметь
    // слабую оценку на исходной сетке пикселей. Перерисовка даёт ещё одно
    // чтение, но никогда не меняет исходный текст и не снижает порог 0,8.
    static func confirmSingle(_ image: CGImage, line: Line, maxUnits: Int,
                              read: (CGImage) throws -> [Line] = { try VisionOCR.read($0, correction: false) }) throws -> String {
        var agreements = 0
        let needed = line.confidence >= 0.5 ? 1 : 2
        for variant in 0..<4 {
            let frame: CGImage?
            switch variant {
            case 0: frame = image
            case 1: frame = strengthen(image)
            default: frame = resize(image, scale: variant == 2 ? 1.5 : 2)
            }
            guard let frame else { continue }
            let retry = try read(frame)
            let raw = retry.map(\.text).joined(separator: " ")
            guard !Privacy.suspect(raw) else { throw Status.sensitive }
            guard !retry.isEmpty else { continue }
            guard retry.count == 1, raw == line.text else { throw Status.uncertain }
            if case .success(let value) = ReplyReader.evaluate(retry, maxLines: 1, maxUnits: maxUnits) {
                agreements += 1
                if agreements == needed { return value }
            }
        }
        throw Status.uncertain
    }

    private static func resize(_ image: CGImage, scale: Double) -> CGImage? {
        let w = Int(Double(image.width)*scale), h = Int(Double(image.height)*scale)
        guard w*h <= 2_000_000, w <= 8192, h <= 8192,
              let context = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                  bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(),
                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return context.makeImage()
    }

    private static func strengthen(_ image: CGImage) -> CGImage? {
        let width = image.width, height = image.height
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                  bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.setBlendMode(.copy)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setBlendMode(.darken)
        for (x, y) in [(0,0), (1,0), (0,1), (-1,0), (0,-1)] {
            ctx.draw(image, in: CGRect(x: x, y: y, width: width, height: height))
        }
        return ctx.makeImage()
    }

    // Повторно читаем только сомнительные строки. Сохраняем координаты
    // общего кадра и проверяем полную реплику, включая стыки строк.
    private static func recheckRows(_ image: CGImage, lines: [Line], maxLines: Int) throws -> [Line] {
        guard lines.count > 1, lines.count <= maxLines else { throw Status.uncertain }
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let ordered = lines.sorted { $0.box.maxY > $1.box.maxY }
        return try ordered.enumerated().map { index, line in
            guard line.confidence < 0.8 else { return line }
            let box = line.box
            let neighbor = index == 0 ? 1 : index - 1
            let pair = Array(ordered[min(index, neighbor)...max(index, neighbor)])
            var context: String?
            if let joined = singleRow(image, lines: pair, maxLines: 2) {
                let check = try VisionOCR.read(joined)
                if check.count == 1, let new = check.first, new.confidence >= 0.8 {
                    context = new.text
                    if context == pair.map(\.text).joined(separator: " ") {
                        return Line(text: line.text, confidence: new.confidence, box: box)
                    }
                }
            }
            let area = CGRect(x: box.minX*w, y: (1-box.maxY)*h, width: box.width*w, height: box.height*h)
                .integral.insetBy(dx: -4, dy: -3)
            guard line.confidence >= 0.5, let row = image.cropping(to: area) else { throw Status.uncertain }
            for correction in [true, false] {
                let result = try VisionOCR.read(row, correction: correction)
                guard result.count == 1, let new = result.first, new.confidence >= 0.8 else { continue }
                let combined = index == 0 ? new.text + " " + pair[1].text : pair[0].text + " " + new.text
                // Исправление слабой строки допускается по совпадению двух
                // сильных чтений. Числа и отрицания нельзя менять по догадке.
                guard Self.agreeOnMeaning([pair.map(\.text).joined(separator: " "), combined, context].compactMap { $0 })
                else { throw Status.uncertain }
                if new.text == line.text || (context == combined && Self.canCorrect(line.text, to: new.text)) {
                    return Line(text: new.text, confidence: new.confidence, box: box)
                }
            }
            throw Status.uncertain
        }
    }

    static func agreeOnMeaning(_ alternatives: [String]) -> Bool {
        let words = ["не", "нет", "ни", "без", "никогда", "no", "not", "never", "without", "cannot", "nobody", "nothing", "нигде", "никто", "ничего", "нельзя"]
        func protected(_ text: String) -> [String] {
            let normalized = text.lowercased().replacingOccurrences(of: "’", with: "'")
            let tokens = normalized.split { !$0.isLetter && !$0.isNumber && $0 != "'" }
            return tokens.map(String.init).filter {
                words.contains($0) || $0.hasSuffix("n't") || $0.contains(where: \.isNumber)
            }
        }
        return Set(alternatives.map(protected)).count <= 1
    }

    static func canCorrect(_ old: String, to new: String) -> Bool {
        return old.count == new.count && agreeOnMeaning([old, new]) &&
            old.filter { !$0.isLetter } == new.filter { !$0.isLetter }
    }

    // Короткое последнее слово на переносе Vision может распознать с низкой
    // уверенностью. Перекомпонуем строки в одну и проверим весь текст заново.
    private static func singleRow(_ image: CGImage, lines: [Line], maxLines: Int) -> CGImage? {
        guard lines.count > 1, lines.count <= maxLines,
              lines.contains(where: { $0.confidence < 0.8 }) else { return nil }
        let w = CGFloat(image.width), h = CGFloat(image.height)
        var rows: [CGImage] = []
        var prior: CGFloat = 0
        for line in lines.sorted(by: { $0.box.maxY > $1.box.maxY }) {
            let box = line.box
            let area = CGRect(x: box.minX*w, y: (1-box.maxY)*h,
                              width: box.width*w, height: box.height*h).integral
            guard line.confidence >= 0.5, !box.isEmpty, area.minY > prior,
                  area.minX > 0, area.maxX < w, area.maxY < h,
                  let row = image.cropping(to: area) else { return nil }
            prior = area.maxY
            rows.append(row)
        }
        let height = rows.map(\.height).max() ?? 0
        let gap = max(5, height/3)
        let width = rows.reduce(28-gap) { $0 + $1.width + gap }
        guard width <= 8192, (height+28)*width <= 2_000_000,
              let ctx = CGContext(data: nil, width: width, height: height+28, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                  bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height+28))
        var x = 14
        for row in rows {
            ctx.draw(row, in: CGRect(x: x, y: 14, width: row.width, height: row.height))
            x += row.width + gap
        }
        return ctx.makeImage()
    }
}
