import Foundation
import Speech

enum ControlError: String, Error {
    case permission = "Нет доступа к окну. Проверьте skydive --access"
    case profile = "Нужна настройка голосов через skydive --setup"
    case hotkeys = "Сочетания заняты или недоступны"
    case muted = "Громкость обоих голосов равна нулю"
}

extension VoiceDesk {
    func executeAsync(_ command: Command) async throws -> String {
        switch command {
        case .stats, .usage, .statsJSON, .doctor, .monitor:
            let version = workflowID
            let snapshot: Usage?
            if engine == .local && command != .usage {
                snapshot = nil
            } else if command == .monitor, let recent = panelSnapshot, recent.id == version,
                      recent.requests == stats.requests, recent.time.duration(to: .now) < .seconds(2) {
                snapshot = recent.usage
            } else {
                snapshot = await live?.snapshot()
                if command == .monitor && version == workflowID {
                    panelSnapshot = (version, stats.requests, .now, snapshot)
                }
            }
            guard version == workflowID else { throw SpeechError.interrupted }
            return try report(command, usage: snapshot)
        default: return try execute(command)
        }
    }

    var stage: String? {
        if suspended { return "Пауза" }
        if waitingForOutput { return "Ожидание аудиовыхода" }
        guard busy else { return nil }
        if speech.repeating { return "Повтор из памяти" }
        if speech.cacheHit { return "Воспроизведение из кэша" }
        if speech.deviceSpeech { return "Системная озвучка" }
        if speech.sentAt == nil { return "Подготовка звука" }
        if speech.firstPacket == nil { return "Ожидание ElevenLabs" }
        return speech.firstBuffer == nil ? "Буферизация" : "Воспроизведение"
    }

    func report(_ command: Command, usage: Usage?) throws -> String {
        let totals = engine == .local && command != .usage ? ["Системные голоса macOS"] : live?.format(usage) ?? []
        switch command {
        case .monitor: return monitor(usage: usage)
        case .stats:
            let session = usage.map { ["За сеанс · \($0.session) симв."] } ?? []
            return (stats.summary + session + totals).joined(separator: "\n")
        case .statsJSON: return try stats.json(usage, limit: live?.profile?.monthly)
        case .doctor:
            let permission = permission?(false) == true ? "Доступ к экрану есть" : "Нет доступа к экрану"
            return ([systemHealth(), permission, activeLabel, engine.rawValue, outputPolicy, queuePolicy, voices,
                     muteWarning, reason?.rawValue, "Ключ и сеть не проверялись"].compactMap { $0 } + totals).joined(separator: "\n")
        default:
            guard live != nil else { return "Реальные запросы · 0" }
            guard live?.hasHistory == true else { return "ElevenLabs не настроен · расход неизвестен" }
            return (["ElevenLabs · символы"] + totals).joined(separator: "\n")
        }
    }

    var outputPolicy: String { requireHeadphones ? "Только наушники" : "Любой стартовый выход" }
    var queuePolicy: String { latestOnly ? "Только последний ответ" : "По очереди" }
    package func muted(_ language: SpokenLanguage) -> Bool { setting("volume", language) == 0 }
    var muteWarning: String? {
        let silent = SpokenLanguage.allCases.filter { setting("volume", $0) == 0 }.map(\.name)
        return silent.isEmpty ? nil : "Звук выключен · " + silent.joined(separator: ", ")
    }

    func setting(_ field: String, _ language: SpokenLanguage?) -> Int {
        let speedField = field == "speedPercent"
        guard let language, let n = defaults.object(forKey: field + "." + language.rawValue) as? Int,
              (speedField ? 50...200 : 0...100).contains(n) else { return speedField ? speed : volume }
        return n
    }

    func clearOverrides(_ field: String) {
        for language in SpokenLanguage.allCases { defaults.removeObject(forKey: field + "." + language.rawValue) }
    }

    func applySettings() {
        output?.volume = setting("volume", activeLanguage)
        output?.speed = setting("speedPercent", activeLanguage)
    }

    var voices: String {
        SpokenLanguage.allCases.map { language in
            let rate = Double(setting("speedPercent", language)) / 100
            if usesDevice || startsLocally {
                return "macOS (\(language.rawValue)) · \(setting("volume", language))% · \(rate)×"
            }
            let id = live?.profile.map { "…" + $0.voice(language).id.suffix(4) } ?? "нет ID"
            return "\(language.name) (\(language.rawValue)) · \(id) · \(setting("volume", language))% · \(rate)×"
        }.joined(separator: "\n")
    }
}
