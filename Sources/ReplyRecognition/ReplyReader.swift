import Foundation
import CoreGraphics

public struct VerifiedReply: Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let session: Session
    public let turn: UInt64
    public let sequence: UInt64
    public let capturedAt: Duration
    public let text: String
    public var description: String { "Реплика №\(turn) [скрыто]" }
    public var debugDescription: String { description }
}

public enum Status: String, Sendable {
    case stopped = "Нет проверенного источника"
    case stale = "Кадр устарел"
    case unsafeRegion = "Область не подтверждена"
    case waiting = "Ожидание завершения"
    case empty = "Ответ отсутствует"
    case unavailable = "Распознавание недоступно"
    case uncertain = "Ненадёжное распознавание"
    case sensitive = "Сработал фильтр"
    case duplicate = "Повтор"
    case accepted = "Ответ выделен"
}

public struct Decision: Sendable {
    public let status: Status
    public let reply: VerifiedReply?
}

/// Один экземпляр обслуживает одну привязку на последовательном фоновом потоке.
/// Источник хранит только последний кадр. Пока идёт OCR, своей очереди у читателя нет.
public final class ReplyReader {
    private let source: any FrameSource
    private let recognize: (CGImage) throws -> [Line]
    private let stability: Duration
    private var session: Session?
    private var window: Window?
    private var lastSequence: UInt64?
    private var lastTime: Duration?
    private var cache: (pixels: Data, result: Result<String, Status>)?
    private var pending: (text: String, since: Duration)?
    private var absentSince: Duration?
    private var emitted: String?
    private var turn: UInt64 = 1
    public private(set) var ocrCount = 0

    public convenience init(source: any FrameSource, stability: Duration = .milliseconds(500)) {
        self.init(source: source, stability: stability, recognize: VisionOCR.read)
    }

    init(source: any FrameSource, stability: Duration = .milliseconds(500),
         recognize: @escaping (CGImage) throws -> [Line]) {
        self.source = source
        self.recognize = recognize
        self.stability = min(.milliseconds(600), max(.milliseconds(350), stability))
        let state = source.state
        session = state.session
        window = Window.select(state.windows)
    }

    public func stop() {
        session = nil
        window = nil
        cache = nil
        pending = nil
        absentSince = nil
        emitted = nil
    }

    private func reject(_ status: Status) -> Decision {
        pending = nil
        absentSince = nil
        return Decision(status: status, reply: nil)
    }

    private func valid(_ state: SourceState) -> Bool {
        guard let session, let window else { return false }
        return state.session == session && session.isActive(at: state.now)
            && Window.select(state.windows) == window
    }

    private func fresh(_ frame: Frame, _ state: SourceState) -> Bool {
        state.latest == frame.sequence && frame.time >= frame.session.start &&
            frame.time <= state.now && state.now - frame.time <= .milliseconds(600)
    }

    public func poll() -> Decision {
        guard valid(source.state), let frame = source.latestFrame(),
              frame.session == session, frame.window == window else {
            stop()
            return reject(.stopped)
        }
        let state = source.state
        guard valid(state) else {
            stop()
            return reject(.stopped)
        }
        guard fresh(frame, state), lastSequence.map({ frame.sequence > $0 }) ?? true,
              lastTime.map({ frame.time > $0 }) ?? true else { return reject(.stale) }
        if let lastTime, frame.time - lastTime > .milliseconds(600) {
            pending = nil
            absentSince = nil
        }
        lastSequence = frame.sequence
        lastTime = frame.time
        guard frame.phase != .ambiguous, let image = frame.window.crop(frame.image),
              let region = ReplyRegion(image) else {
            cache = nil
            return reject(.unsafeRegion)
        }
        if frame.phase == .absent && region.blank {
            pending = nil
            cache = nil
            let start = absentSince ?? frame.time
            absentSince = start
            if frame.time - start >= stability, emitted != nil {
                turn += 1
                emitted = nil
            }
            return Decision(status: .empty, reply: nil)
        }
        absentSince = nil
        guard frame.phase == .complete, !region.blank else {
            cache = nil
            return reject(.waiting)
        }

        if cache?.pixels != region.pixels {
            ocrCount += 1
            do {
                cache = (region.pixels, Self.evaluate(try recognize(region.image)))
            } catch {
                cache = (region.pixels, .failure(.unavailable))
            }
        }
        let current = source.state
        guard valid(current) else {
            stop()
            return reject(.stopped)
        }
        guard fresh(frame, current), current.now >= state.now, let cache else {
            self.cache = nil
            return reject(.stale)
        }
        switch cache.result {
        case .failure(let status): return reject(status)
        case .success(let text):
            if text == emitted { return reject(.duplicate) }
            if pending?.text != text { pending = (text, frame.time) }
            guard let pending, frame.time - pending.since >= stability else {
                return Decision(status: .waiting, reply: nil)
            }
            emitted = text
            self.pending = nil
            let reply = VerifiedReply(session: frame.session, turn: turn, sequence: frame.sequence, capturedAt: frame.time, text: text)
            return Decision(status: .accepted, reply: reply)
        }
    }

    static func evaluate(_ lines: [Line], maxLines: Int = 3, maxUnits: Int = 280) -> Result<String, Status> {
        guard (1...maxLines).contains(lines.count) else { return .failure(.uncertain) }
        var top: CGFloat = 1
        var parts: [String] = []
        // Vision отсчитывает Y снизу. Соседние колонки считаем неоднозначными.
        for line in lines.sorted(by: { $0.box.maxY > $1.box.maxY }) {
            guard line.confidence >= 0.8, !line.box.isEmpty,
                  line.box.minX > 0, line.box.maxX < 1, line.box.minY > 0, line.box.maxY < top,
                  !line.text.contains("�"), line.text.contains(where: { $0.isLetter || $0.isNumber })
            else { return .failure(.uncertain) }
            top = line.box.minY
            parts.append(line.text)
        }
        let text = parts.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard text.utf16.count <= maxUnits else { return .failure(.uncertain) }
        guard !Privacy.suspect(text) else { return .failure(.sensitive) }
        return .success(text)
    }
}

extension Status: Error {}
