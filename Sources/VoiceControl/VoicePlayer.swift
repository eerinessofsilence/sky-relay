import Foundation
import Speech

@MainActor package final class VoicePlayer: BufferedPlayer {
    private var output: AudioOutput?
    var speed = 100 {
        didSet { output?.speed = Float(speed) / 100 }
    }
    package var volume = 35 {
        didSet { output?.volume = Float(volume) / 100 }
    }

    package init() {}

    private func prepareOutput() throws {
        if output == nil {
            let player = try AudioOutput()
            player.speed = Float(speed) / 100
            output = player
        }
    }

    package func enqueue(_ pcm: Data, final: Bool, played: @escaping @MainActor @Sendable () -> Void) throws {
        try prepareOutput()
        guard let output else { throw SpeechError.player }
        output.volume = Float(volume) / 100
        try output.enqueue(pcm, final: final, played: played)
    }

    package var recoveryBytes: Int { output?.recoveryBytes ?? 0 }
    private var warm = false
    func warmUp() throws {
        try prepareOutput()
        try output?.warmUp()
        warm = true
    }
    func coolDown() {
        warm = false
        output?.stop()
        output = nil
    }
    package func stop() {
        if warm { output?.silence() } else { output?.stop() }
    }
}
