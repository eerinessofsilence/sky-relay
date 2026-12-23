import CoreText
import Foundation
import ReplyRecognition

/// Все координаты и строки придуманы для S1. Картинки существуют только в памяти.
package final class Scene: FrameSource {
    package var state: SourceState
    package var frame: Frame?
    package let window: Window
    package let session: Session
    private let dark: Bool

    package init(scale: CGFloat = 1, dark: Bool = false, session: Session? = nil) {
        self.session = session ?? Session(id: UUID(), generation: 1, start: .zero, deadline: .seconds(120))
        self.dark = dark
        window = Window(bundleID: "com.openai.sky.dive", pid: 10, version: "synthetic",
                        id: 42, display: 1, generation: 1,
                        bounds: CGRect(x: 100, y: 50, width: 840, height: 340),
                        scale: scale, visible: true,
                        replies: [CGRect(x: 20, y: 60, width: 800, height: 150)],
                        input: CGRect(x: 20, y: 240, width: 800, height: 80))
        state = SourceState(session: self.session, windows: [window], latest: 0, now: self.session.start)
    }

    package func latestFrame() -> Frame? { frame }

    package func show(_ image: CGImage, at ms: Int, phase: Frame.Phase = .complete) {
        show(image, atTime: .milliseconds(ms), phase: phase)
    }

    package func show(_ image: CGImage, atTime time: Duration, phase: Frame.Phase = .complete) {
        state.latest += 1
        state.now = time
        frame = Frame(session: session, window: window, sequence: state.latest, time: state.now,
                      phase: phase, image: image)
    }

    package func render(_ text: String, input: String = "Открой файл 789 |",
                        transparent: Bool = false, x: CGFloat = 44) throws -> CGImage {
        enum RenderError: Error { case bitmap }
        let scale = window.scale
        let width = Int(window.bounds.width * scale)
        let height = Int(window.bounds.height * scale)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw RenderError.bitmap }
        context.scaleBy(x: scale, y: scale)
        context.setFillColor(gray: dark ? 0.08 : 1, alpha: transparent ? 0.45 : 1)
        context.fill(CGRect(origin: .zero, size: window.bounds.size))
        let attributes: [NSAttributedString.Key: Any] = [
            .init(kCTFontAttributeName as String): CTFontCreateWithName("HelveticaNeue" as CFString, 36, nil),
            .init(kCTForegroundColorAttributeName as String): CGColor(gray: dark ? 1 : 0, alpha: 1),
        ]
        func draw(_ string: String, left: CGFloat, baseline: CGFloat) {
            context.textPosition = CGPoint(x: left, y: window.bounds.height - baseline)
            CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: string, attributes: attributes)), context)
        }
        draw("Чужое окно 456", left: 44, baseline: 42)
        for (index, line) in text.components(separatedBy: "\n").enumerated() {
            draw(line, left: x, baseline: 116 + CGFloat(index) * 60)
        }
        draw(input, left: 44, baseline: 290)
        guard let image = context.makeImage() else { throw RenderError.bitmap }
        return image
    }
}
