import CoreGraphics
import Foundation

/// Проверка для однотонной синтетической панели. Не принимаем пиксели
/// прозрачного фона и строки, касающиеся края вырезанной области.
struct ReplyRegion {
    let pixels: Data
    let blank: Bool
    let image: CGImage

    init?(_ crop: CGImage) {
        let width = crop.width, height = crop.height
        let length = width * height * 4
        guard let context = CGContext(data: nil, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = context.data else { return nil }
        context.draw(crop, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = data.bindMemory(to: UInt8.self, capacity: length)
        var left = width, top = height, right = -1, bottom = -1
        for index in 0..<(width * height) {
            let i = index * 4
            guard bytes[i + 3] == 255 else { return nil }
            if bytes[i] != bytes[0] || bytes[i + 1] != bytes[1] || bytes[i + 2] != bytes[2] {
                let x = index % width, y = index / width
                guard x >= 3, x < width - 3, y >= 3, y < height - 3 else { return nil }
                left = min(left, x)
                right = max(right, x)
                top = min(top, y)
                bottom = max(bottom, y)
            }
        }
        guard let image = context.makeImage() else { return nil }
        // На большой пустой панели Vision иногда не находит одиночную цифру.
        // Увеличиваем маленький знак со всеми его пикселями и полями до OCR.
        let inkHeight = bottom - top + 1
        if (16...36).contains(inkHeight), right - left + 1 <= inkHeight,
           width >= 80, height >= 80 {
            let x = min(width - 80, max(0, (left + right) / 2 - 40))
            let y = min(height - 80, max(0, (top + bottom) / 2 - 40))
            guard let tile = image.cropping(to: CGRect(x: x, y: y, width: 80, height: 80)),
                  let zoom = CGContext(data: nil, width: 160, height: 160, bitsPerComponent: 8,
                                       bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            zoom.interpolationQuality = .high
            zoom.draw(tile, in: CGRect(x: 0, y: 0, width: 160, height: 160))
            guard let enlarged = zoom.makeImage() else { return nil }
            self.image = enlarged
        } else {
            self.image = image
        }
        pixels = Data(bytes: data, count: length)
        blank = right < 0
    }
}
