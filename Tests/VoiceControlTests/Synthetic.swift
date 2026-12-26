import Foundation
import CoreGraphics
import ReplyRecognition
import Speech
import SyntheticFrames
@testable import VoiceControl

/// В сборке S3 нет фабрики реальных окон. Работа с пикселями остаётся вне MainActor.
actor TestWindow: Input {
    private let scene: Scene
    private let reader: ReplyReader
    private var image: CGImage?

    init(session: Session) {
        let source = Scene(session: session)
        scene = source
        reader = ReplyReader(source: source)
    }

    func read(at time: Duration) throws -> Decision {
        try Task.checkCancellation()
        if image == nil { image = try scene.render("Проверка не пройдена.") }
        guard let image else { throw SpeechError.denied }
        scene.show(image, atTime: time)
        return reader.poll()
    }
}

private struct TestCredential: KeySource {
    func read() throws -> String { UUID().uuidString }
}

@MainActor final class SimulatedStream: Transport {
    private(set) var started = 0

    func start(_ request: URLRequest, voice: Voice, receive: @escaping Receiver) throws -> () -> Void {
        guard let url = request.url, let tone = Timbre.allCases.first(where: { $0.id == voice.id })
        else { throw SpeechError.denied }
        started += 1
        let job = Task {
            let sound = Signals.tone(tone.rawValue * 3 + (voice.model == .flash ? 0 : 1))
            guard !Task.isCancelled else { return }
            receive(.response(url: url, status: 200, type: "audio/pcm", size: sound.count, reported: nil))
            for offset in stride(from: 0, to: sound.count, by: 2400) {
                try await Task.sleep(for: .milliseconds(20))
                try Task.checkCancellation()
                receive(.bytes(sound.subdata(in: offset..<(offset + 2400))))
            }
            if !Task.isCancelled { receive(.end) }
        }
        return { job.cancel() }
    }

    func controller(ledger: Ledger, player: any Player, now: @escaping () -> Duration) -> SpeechController {
        SpeechController(transport: self, keys: TestCredential(), ledger: ledger, player: player, now: now)
    }
}

extension VoiceDesk {
    convenience init(ledger: Ledger, defaults: UserDefaults, player: any Player, stream: SimulatedStream,
                     automated: Bool, now: @escaping () -> Duration) {
        self.init(ledger: ledger, defaults: defaults, player: player,
                  local: stream.controller(ledger: ledger, player: player, now: now),
                  automated: automated, now: now)
        makeInput = { TestWindow(session: $0) }
    }
}
