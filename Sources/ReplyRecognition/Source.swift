import Foundation
import CoreGraphics

/// Геометрия в точках от левого верхнего угла. Области локальны для окна.
public struct Window: Equatable {
    public var bundleID: String
    public var pid: Int32
    public var version: String
    public var id, display: UInt32
    public var generation: UInt64
    public var bounds: CGRect
    public var scale: CGFloat
    public var visible: Bool
    public var replies: [CGRect]
    public var input: CGRect

    public init(bundleID: String, pid: Int32, version: String, id: UInt32, display: UInt32,
                generation: UInt64, bounds: CGRect, scale: CGFloat, visible: Bool,
                replies: [CGRect], input: CGRect) {
        self.bundleID = bundleID
        self.pid = pid
        self.version = version
        self.id = id
        self.display = display
        self.generation = generation
        self.bounds = bounds
        self.scale = scale
        self.visible = visible
        self.replies = replies
        self.input = input
    }

    static func select(_ windows: [Window]) -> Window? {
        let candidates = windows.filter { $0.visible && $0.bundleID == "com.openai.sky.dive" }
        guard candidates.count == 1, let window = candidates.first,
              window.pid > 0, window.id > 0, window.display > 0, !window.version.isEmpty,
              window.scale.isFinite, window.scale > 0, window.replies.count == 1,
              let reply = window.replies.first else { return nil }
        let local = CGRect(origin: .zero, size: window.bounds.size)
        guard !local.isEmpty, !reply.isEmpty, !window.input.isEmpty,
              local.contains(reply), local.contains(window.input),
              !reply.intersects(window.input) else { return nil }
        return window
    }

    func crop(_ image: CGImage) -> CGImage? {
        let pixels = CGAffineTransform(scaleX: scale, y: scale)
        guard bounds.size.applying(pixels) == CGSize(width: image.width, height: image.height),
              image.width <= 8192, image.height <= 8192, let region = replies.first else { return nil }
        let rect = region.applying(pixels)
        guard rect == rect.integral, rect.width * rect.height <= 2_000_000,
              rect.width >= 16, rect.height >= 16 else { return nil }
        return image.cropping(to: rect)
    }
}

public struct Session: Equatable, Sendable {
    public let id: UUID
    public let generation: UInt64
    public let start: Duration
    public let deadline: Duration?

    public init(id: UUID, generation: UInt64, start: Duration, deadline: Duration?) {
        self.id = id
        self.generation = generation
        self.start = start
        self.deadline = deadline
    }

    public func isActive(at time: Duration) -> Bool {
        time >= start && (deadline.map { time < $0 } ?? true)
    }
}

/// Снимок состояния берётся независимо от картинки, в том числе после OCR.
/// nil вместо сессии означает остановку или выход из разговорного режима.
public struct SourceState {
    public var session: Session?
    public var windows: [Window]
    public var latest: UInt64
    public var now: Duration

    public init(session: Session?, windows: [Window], latest: UInt64, now: Duration) {
        self.session = session
        self.windows = windows
        self.latest = latest
        self.now = now
    }
}

public struct Frame {
    /// Сигнал проверенной разметки. Если окончание неизвестно, выбирается composing.
    public enum Phase { case composing, complete, absent, ambiguous }

    public var session: Session
    public var window: Window
    public var sequence: UInt64
    public var time: Duration
    public var phase: Phase
    public var image: CGImage

    public init(session: Session, window: Window, sequence: UInt64, time: Duration,
                phase: Phase, image: CGImage) {
        self.session = session
        self.window = window
        self.sequence = sequence
        self.time = time
        self.phase = phase
        self.image = image
    }
}

public protocol FrameSource {
    var state: SourceState { get }
    func latestFrame() -> Frame?
}
