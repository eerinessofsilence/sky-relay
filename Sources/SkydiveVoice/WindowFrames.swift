import VoiceControl
import Foundation
import ScreenCaptureKit
import ReplyRecognition

/// Единственный актуальный кадр. В очередь делегата не передаются задачи OCR.
/// Всё изменяемое состояние защищено lock. Буфер ScreenCaptureKit не удерживается.
final class WindowFrames: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var latest: CGImage?
    private var received: ContinuousClock.Instant?
    private var previousData: Data?
    private var previousStride = 0
    private var stopped = false
    private let width: Int, height: Int

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    func close() {
        lock.withLock { latest = nil; previousData = nil; stopped = true }
    }

    func snapshot() throws -> CGImage {
        try lock.withLock {
            guard !stopped else { throw CaptureProblem.changed }
            guard let latest else { throw Status.waiting }
            return latest
        }
    }

    func arrival(of image: CGImage) -> ContinuousClock.Instant? {
        lock.withLock { !stopped && latest === image ? received : nil }
    }

    func current(_ image: CGImage?) -> Bool {
        lock.withLock { !stopped && image != nil && latest === image }
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) { close() }

    func expectsImage(_ status: SCFrameStatus) -> Bool {
        switch status {
        case .complete, .started: return true
        case .idle: return false
        case .suspended:
            // Устаревший снимок не подтверждает ни ответ, ни его исчезновение.
            // Ждём новый кадр того же потока, проверки окна продолжаются.
            lock.withLock { latest = nil; previousData = nil }
            return false
        default:
            close()
            return false
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let raw = info.first?[.status] as? Int, let status = SCFrameStatus(rawValue: raw)
        else { close(); return }
        guard expectsImage(status) else { return }
        guard let buffer = sampleBuffer.imageBuffer else {
            if status != .started { close() }
            return
        }
        guard CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height,
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { close(); return }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        guard let base = CVPixelBufferGetBaseAddress(buffer), stride >= width*4 else { close(); return }
        guard stride <= width*4 + 4096 else { close(); return }
        accept(UnsafeRawPointer(base), stride: stride)
    }

    func accept(_ data: Data, stride: Int) {
        guard stride >= width*4, stride <= width*4 + 4096, data.count == stride*height else { close(); return }
        data.withUnsafeBytes { bytes in
            if let base = bytes.baseAddress { accept(base, stride: stride) }
        }
    }

    // Вызовы приходят с последовательной очереди SCStream. Сначала сравниваем
    // видимые байты, не копируем буфер или межстрочное выравнивание при дубликате.
    private func accept(_ base: UnsafeRawPointer, stride: Int) {
        let (prior, oldStride) = lock.withLock { (previousData, previousStride) }
        let rowLength = width * 4
        if let prior, prior.withUnsafeBytes({ bytes -> Bool in
            guard let old = bytes.baseAddress else { return false }
            if stride == rowLength && stride == oldStride {
                return memcmp(old, base, stride * height) == 0
            }
            return (0..<height).allSatisfy {
                memcmp(old + $0 * oldStride, base + $0 * stride, rowLength) == 0
            }
        }) { return }
        let data = Data(bytes: base, count: stride*height)
        guard let provider = CGDataProvider(data: data as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: [.byteOrder32Little, CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue)],
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { close(); return }
        lock.withLock {
            guard !stopped else { return }
            received = .now
            latest = image
            previousStride = stride
            previousData = data
        }
    }
}

@MainActor final class OverlayReader {
    let window: SkydiveWindow
    let frames: WindowFrames
    private let stream: SCStream
    private var closed = false
    private var processed: CGImage?
    private var previous = [Caption]()
    private var reusable = [Caption]()
    private var cached: Result<Caption.Batch, Error>?
    var rejected: [CGRect] { (try? cached?.get().rejected) ?? [] }
    private var checked = ContinuousClock.now

    private(set) var newFrameAt: ContinuousClock.Instant?

    init(window: SkydiveWindow, permitted: () -> Bool) async throws {
        self.window = window
        let config = try window.configuration()
        frames = WindowFrames(width: config.width, height: config.height)
        stream = SCStream(filter: try await window.resolve(), configuration: config, delegate: frames)
        try stream.addStreamOutput(frames, type: .screen,
            sampleHandlerQueue: DispatchQueue(label: "SkydiveVoice.video", qos: .userInitiated))
        try Task.checkCancellation()
        guard permitted() else { throw CaptureProblem.changed }
        do { try await stream.startCapture() }
        catch {
            // Окно могло закрыться между перечислением и запуском потока.
            // Ошибка действующего окна остаётся ошибкой захвата.
            _ = try await window.resolve()
            throw CaptureProblem.stream
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        frames.close()
        processed = nil
        selected = nil
        previous.removeAll()
        reusable.removeAll()
        cached = nil
        stream.stopCapture(completionHandler: nil)
    }

    var isCurrent: Bool { frames.current(processed) }

    var selected: Caption?

    func validate(once: Bool, force: Bool = false) async throws -> Bool {
        // Если окно проверено в этом же такте, не перечисляем окна дважды.
        if force || checked.duration(to: .now) >= .milliseconds(40) {
            _ = try await window.resolve()
            checked = .now
        }
        if isCurrent { return true }
        // При анимации соседа даём один шанс свежему кадру. Обязательны
        // проверка всего слоя, та же позиция и точные пиксели выбранной реплики.
        guard !once, let selected else { return false }
        do {
            let fresh = try await read(once: false)
            return isCurrent && fresh.contains { $0.samePanel(as: selected) }
        } catch is Status { return false }
        catch is Caption.Problem { return false }
    }

    private(set) var timing = FrameTiming()
    func read(once: Bool) async throws -> [Caption] {
        if checked.duration(to: .now) >= .milliseconds(400) {
            _ = try await window.resolve()
            checked = .now
        }
        let image = try frames.snapshot()
        newFrameAt = nil
        timing = FrameTiming()
        if image === processed, let cached { return try cached.get().captions }
        let old = previous
        let cache = reusable
        let scale = CGFloat(window.scale)
        let meter = VisionTiming()
        let scanStart = ContinuousClock.now
        let result = await Task.detached(priority: .userInitiated) {
            VisionTiming.$current.withValue(meter) {
                Result { try Caption.scan(image: image, previous: old, cache: cache, oneColumn: once, scale: scale) }
            }
        }.value
        let scan = scanStart.duration(to: .now)
        try Task.checkCancellation()
        guard let arrival = frames.arrival(of: image) else {
            // Сохраняем только результат OCR для точного сравнения пикселей.
            // Устаревший кадр не участвует в выборе и подтверждении плашек.
            reusable = (try? result.get().captions) ?? []
            throw Status.stale
        }
        timing = FrameTiming(wait: arrival.duration(to: scanStart), scan: scan, ocr: meter.elapsed)
        newFrameAt = arrival
        reusable.removeAll()
        processed = image
        cached = result
        let caption = try result.get().captions
        previous = caption
        return caption
    }
}
