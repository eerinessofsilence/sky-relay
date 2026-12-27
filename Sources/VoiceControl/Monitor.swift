import Foundation
import LocalChannel
import Speech

extension VoiceDesk {
    func monitor(usage: Usage?) -> String {
        let label = activeLanguage.map { usesDevice ? $0.rawValue : $0.name } ?? "—"
        let level = setting("volume", activeLanguage)
        let rate = Double(setting("speedPercent", activeLanguage)) / 100
        var rows = [
            "sky-relay   \(activeLabel) · \(engineLabel) · \(label) · \(level)% · \(rate)×",
            reason?.rawValue ?? stage ?? diagnostic ?? recognition?.rawValue ?? "Ожидание",
            "RU \(stats.startsByLanguage["ru"]!)   EN \(stats.startsByLanguage["en"]!)   POST \(stats.requests)   кэш \(stats.hits)   экономия \(stats.saved) симв.",
            "Кадр → плеер   \(stats.trend)  \(stats.last["total"].map { "\($0) мс" } ?? "—")"
        ]
        for (key, label) in SessionStats.labels {
            guard let ms = stats.last[key] else { continue }
            let bar = String(repeating: "▮", count: min(24, (ms + 49) / 50))
            rows.append("\(label)   \(bar) \(ms) мс")
        }
        if let usage, let limit = live?.profile?.monthly {
            rows.append("За месяц \(usage.month) / \(limit) симв. · неизвестно \(usage.unknown)")
        }
        if let providerMessage { rows.append(providerMessage) }
        rows.append("P пауза/продолжить   N пропуск   R повтор   Q закрыть панель")
        return rows.joined(separator: "\n")
    }

    func updateDictionary(_ args: [String]) throws -> String {
        var words = args == ["clear"] ? [:] : try dictionary.words
        if args == ["list"] {
            return words.isEmpty ? "Словарь пуст" : words.keys.sorted().map { "\($0) → \(words[$0]!)" }.joined(separator: "\n")
        }
        guard mode == .off, !reviewing else { throw SpeechError.denied }
        if args == ["clear"] { words.removeAll() }
        else if args.count == 3, args[0] == "add" { words[args[1]] = args[2] }
        else if args.count == 2, args[0] == "remove" {
            guard words.removeValue(forKey: args[1]) != nil else { throw SpeechError.denied }
        }
        else { throw SpeechError.denied }
        defaults.set(try Pronunciation(words).words, forKey: "pronunciation")
        return "Правил произношения · \(words.count)"
    }
}

extension CLI {
    static func monitor() throws -> Int32 {
        let interactive = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
        func write(_ text: String) throws {
            try FileHandle.standardOutput.write(contentsOf: Data(text.utf8))
        }
        if interactive {
            sv_monitor_interrupts()
            try write("\u{1B}[?1049h")
        }
        defer { if interactive { try? write("\u{1B}[?1049l") } }
        return try runPanel(interactive: interactive, request: { try call($0, directory: directory) },
                            read: sv_monitor_key, write: write)
    }

    static func runPanel(interactive: Bool, request: (String) throws -> String,
                         read: () -> Int32, write: (String) throws -> Void) throws -> Int32 {
        var notice = ""
        while true {
            let value = try request("monitor")
            guard value.hasPrefix("0 ") else { return 1 }
            try write((interactive ? "\u{1B}[H\u{1B}[J" : "") + value.dropFirst(2) + "\n" + notice)
            if !interactive { return 0 }
            let action: String
            switch read() {
            case 81, 113, 4, -1: return 0
            case 80, 112: action = "toggle"
            case 78, 110: action = "skip"
            case 82, 114: action = "replay"
            default: continue
            }
            let result = try request(action)
            notice = result.hasPrefix("0 ") ? "" : "Сейчас действие недоступно"
        }
    }
}
