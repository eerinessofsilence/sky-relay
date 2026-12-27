import Foundation
import ReplyRecognition
import SyntheticFrames
import Speech
import VoiceControl

@MainActor final class SilentPlayer: Player {
    func schedule(_ pcm: Data, played: @escaping @MainActor @Sendable () -> Void) throws {
        Task { played() }
    }
    func stop() {}
}

func sample(_ text: String) throws -> ReviewedText {
    let scene = Scene()
    let crop = try scene.render(text).cropping(to: CGRect(x: 20, y: 60, width: 800, height: 150))
    guard let crop else { throw SpeechError.format }
    return try ReviewedText(crop: crop)
}

@MainActor func demonstrate() async throws {
    let arguments = Array(CommandLine.arguments.dropFirst())
    guard arguments.isEmpty || arguments == ["--silent"] || arguments == ["--render-only"] else { exit(64) }
    let silent = arguments == ["--silent"]
    let player: any Player = arguments.isEmpty ? VoicePlayer() : SilentPlayer()
    let speech = SpeechController.offline(player: player)
    defer { speech.stop() }
    let cache = CaptionAudioCache()
    let russian = "Проверка не пройдена."
    print(silent ? "Демо · имитация синтеза и плеера" : "Демо · системные голоса macOS")
    for (i, text) in [russian, "Sound check.", russian].enumerated() {
        let start = ContinuousClock.now
        let line = try await Task.detached { try sample(text) }.value
        let ms = Int(start.duration(to: .now) / .milliseconds(1))
        guard line.text == text else { throw SpeechError.format }
        var gate = CaptionGate(hopeOnly: false)
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 150)
        guard !gate.ready(text, bounds: bounds, at: .zero),
              gate.ready(text, bounds: bounds, at: .milliseconds(400)) else { throw SpeechError.denied }
        var hit: Bool?
        try speech.speakDevice(.response(line), dictionary: .empty, cache: cache,
            render: { phrase, language in
                if silent { return Data(count: 2400) }
                return try await SystemVoice.render(phrase, language: language)
            }, verified: { true }, started: { hit = $0 })
        while speech.busy {
            guard start.duration(to: .now) < .seconds(25) else { throw SpeechError.timeout }
            try await Task.sleep(for: .milliseconds(20))
        }
        guard speech.error == nil, hit == (i == 2) else { throw speech.error ?? SpeechError.player }
        print("\(SpokenLanguage.detect(text).rawValue) · OCR \(ms) мс · \(i == 2 ? "повтор из памяти" : "готово") · \(text)")
    }
    do {
        _ = try await Task.detached { try sample("My password.") }.value
        throw SpeechError.denied
    } catch Status.sensitive {
        print("Чувствительная строка отброшена · отправок 0")
    }
}

do { try await demonstrate() }
catch {
    print("Не удалось завершить демо. Проверьте голоса ru-RU и en-US или запустите --demo --silent.")
    exit(1)
}
