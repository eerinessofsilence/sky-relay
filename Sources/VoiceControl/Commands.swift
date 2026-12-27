import Foundation
import LocalChannel
import TurnSignal
import Speech

package enum LoginItemError: Error { case unconfirmed }

enum Command: Equatable, Sendable {
    case engine(Engine), dictionary([String]), history(Int, Bool)
    case explain, benchmark, monitor, toggle
    case status, usage, stop, test, check, listen, once, access, quit, replay
    case volume(Int), limit(Int), speed(Int)
    case stats, pause, resume, autostart(Bool?)
    case notify(Phrase, String)
    case doctor, statsJSON, skip, voices, clearCache, newOnly, watch
    case output(Bool), queue(Bool), hotkeys(Bool?), codex(Bool?)
    case voiceSpeed(SpokenLanguage, Int), voiceVolume(SpokenLanguage, Int)

    init(_ name: String, input: Data) throws {
        guard input.isEmpty || name == "notify" || name == "dictionary" else { throw SpeechError.denied }
        for language in SpokenLanguage.allCases {
            for property in ["speed", "volume"] {
                let prefix = "\(property)-\(language.rawValue)-"
                if name.hasPrefix(prefix) {
                    let suffix = name.dropFirst(prefix.count)
                    guard suffix.count <= 4 else { throw SpeechError.denied }
                    switch try Command(property + "-" + suffix, input: Data()) {
                    case let .speed(n): self = .voiceSpeed(language, n)
                    case let .volume(n): self = .voiceVolume(language, n)
                    default: throw SpeechError.denied
                    }
                    return
                }
            }
        }
        switch name {
        case "benchmark": self = .benchmark
        case "explain": self = .explain
        case "monitor": self = .monitor
        case "toggle": self = .toggle
        case "dictionary":
            guard input.count <= 512, let args = try? JSONDecoder().decode([String].self, from: input),
                  !args.isEmpty, args.count <= 3 else { throw SpeechError.denied }
            self = .dictionary(args)
        case let value where value.hasPrefix("engine-"):
            guard let engine = Engine(rawValue: String(value.dropFirst(7))) else { throw SpeechError.denied }
            self = .engine(engine)
        case "replay-slow": self = .history(1, true)
        case let value where value.hasPrefix("replay-"):
            let slow = value.hasSuffix("-slow")
            let digits = value.dropFirst(7).dropLast(slow ? 5 : 0)
            guard let n = Int(digits), String(n) == digits, (1...16).contains(n) else { throw SpeechError.denied }
            self = .history(n, slow)
        case "doctor": self = .doctor
        case "watch": self = .watch
        case "voices": self = .voices
        case "skip": self = .skip
        case "cache-clear": self = .clearCache
        case "new-only": self = .newOnly
        case "stats-json": self = .statsJSON
        case "output-headphones", "output-any": self = .output(name.hasSuffix("headphones"))
        case "queue-latest", "queue-sequential": self = .queue(name.hasSuffix("latest"))
        case "hotkeys-on", "hotkeys-off", "hotkeys-status":
            self = .hotkeys(name.hasSuffix("status") ? nil : name.hasSuffix("-on"))
        case "codex-on", "codex-off", "codex-status":
            self = .codex(name.hasSuffix("status") ? nil : name.hasSuffix("-on"))
        case "stats": self = .stats
        case "pause": self = .pause
        case "resume": self = .resume
        case "autostart-status": self = .autostart(nil)
        case "autostart-on": self = .autostart(true)
        case "autostart-off": self = .autostart(false)
        case let value where value.hasPrefix("speed-"):
            let digits = value.dropFirst(6).split(separator: ".", omittingEmptySubsequences: false)
            guard (1...2).contains(digits.count), digits[0].count == 1,
                  digits.allSatisfy({ (1...2).contains($0.count) && $0.utf8.allSatisfy { (48...57).contains($0) } }),
                  let n = Int(digits[0] + ((digits.count == 2 ? String(digits[1]) : "") + "00").prefix(2)),
                  (50...200).contains(n) else { throw SpeechError.denied }
            self = .speed(n)
        case "check": self = .check
        case "once": self = .once
        case let value where value.hasPrefix("limit-"):
            guard let n = Int(value.dropFirst(6)), (1...150000).contains(n),
                  value == "limit-\(n)" else { throw SpeechError.denied }
            self = .limit(n)
        case "listen": self = .listen
        case "access": self = .access
        case "quit": self = .quit
        case "replay": self = .replay
        case let value where value.hasPrefix("volume-"):
            guard let level = Int(value.dropFirst(7)), (0...100).contains(level),
                  value == "volume-\(level)" else { throw SpeechError.denied }
            self = .volume(level)
        case "status": self = .status
        case "usage": self = .usage
        case "stop": self = .stop
        case "test": self = .test
        case "notify":
            struct Notice: Decodable {
                let version: Int
                let event: Phrase
                let event_id: String
            }
            guard input.count <= 512,
                  let fields = try? JSONSerialization.jsonObject(with: input) as? [String: Any],
                  Set(fields.keys) == ["version", "event", "event_id"],
                  let value = try? JSONDecoder().decode(Notice.self, from: input), value.version == 1,
                  [.blocked, .user, .uat].contains(value.event),
                  (1...64).contains(value.event_id.utf8.count),
                  value.event_id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                      (97...122).contains($0) || $0 == 45 || $0 == 95 }) else { throw SpeechError.denied }
            self = .notify(value.event, value.event_id)
        default: throw SpeechError.denied
        }
    }

    init(packet: Data, now: UInt64 = DispatchTime.now().uptimeNanoseconds) throws {
        guard let end = packet.firstIndex(of: 10),
              let head = String(data: packet[..<end], encoding: .utf8) else {
            throw SpeechError.denied
        }
        let fields = head.split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 3, fields[0] == "1", let sent = UInt64(fields[1]),
              sent <= now, now - sent < 2_000_000_000 else { throw SpeechError.denied }
        try self.init(String(fields[2]), input: Data(packet.dropFirst(end + 1)))
    }
}

extension VoiceDesk {
    func execute(_ command: Command) throws -> String {
        switch command {
        case .engine(let choice):
            guard mode == .off, !reviewing else { throw SpeechError.denied }
            defaults.set(choice.rawValue, forKey: "engine")
            return "Синтез · " + choice.rawValue
        case .dictionary(let args): return try updateDictionary(args)
        case .benchmark: return benchmark.report
        case .explain:
            return [providerMessage, reason?.rawValue, stage, diagnostic, recognition?.rawValue, stats.explanation]
                .compactMap { $0 }.joined(separator: "\n")
        case .toggle: return try execute(suspended ? .resume : .pause)
        case .history(let n, let slow): try repeatAudio(n, slow: slow)
        case .stats, .usage, .statsJSON, .doctor, .monitor:
            return try report(command, usage: engine == .local && command != .usage ? nil : try? live?.usage())
        case .watch:
            return [activeLabel, reason?.rawValue, stage, diagnostic, recognition?.rawValue, latency,
                    "стартов \(stats.starts) · POST \(stats.requests) · кэш \(stats.hits)"]
                .compactMap { $0 }.joined(separator: " · ")
        case .voices: return voices
        case .skip:
            guard continuous, busy, speech.sentAt != nil || speech.cacheHit || speech.deviceSpeech || speech.repeating else { throw SpeechError.denied }
            speech.skip()
            return "Звук пропущен · отправленный запрос учитывается"
        case .clearCache:
            cache = continuous ? CaptionAudioCache() : nil
            speech.forgetReplay()
            return "Кэш и повтор очищены"
        case let .voiceSpeed(language, n), let .voiceVolume(language, n):
            let field = command == .voiceSpeed(language, n) ? "speedPercent" : "volume"
            defaults.set(n, forKey: field + "." + language.rawValue)
            applySettings()
            return voices
        case let .output(headphones):
            defaults.set(headphones, forKey: "headphonesOnly")
            if automatic && (!routeReady() || waitingForOutput) { routeChanged?() }
            return outputPolicy
        case let .queue(latest):
            defaults.set(latest, forKey: "latestOnly")
            return queuePolicy
        case let .codex(enabled):
            if let enabled {
                if enabled && mode == .off && !reviewing { select(.quiet) }
                if !enabled && codexEnabled && mode == .quiet { stop() }
                guard !enabled || mode == .quiet else { throw SpeechError.denied }
                codexEnabled = enabled
            }
            return codexEnabled ? "Сигнал Codex включён" : "Сигнал Codex выключен"
        case let .hotkeys(enabled):
            if let enabled, enabled != hotkeysEnabled {
                guard hotkeyToggle?(enabled) == true else { throw ControlError.hotkeys }
                hotkeysEnabled = enabled
            }
            return hotkeysEnabled ? "Горячие клавиши включены" : "Горячие клавиши выключены"
        case .pause, .resume:
            try suspendReading(command == .pause)
            return suspended ? "Пауза · продолжить через skydive --resume" : "Автоозвучка включена"
        case let .speed(n):
            setSpeed(n)
            return "Скорость \(Double(speed) / 100)×"
        case let .autostart(enabled):
            guard let loginItem else { throw LoginItemError.unconfirmed }
            do { return try loginItem(enabled) } catch { throw LoginItemError.unconfirmed }
        case .status:
            return [activeLabel, stage, outputPolicy, queuePolicy, muteWarning, suspended ? "Пауза · захват приостановлен" : nil, reason?.rawValue, waitingForOutput ? "Жду наушники или прежний аудиовыход" : nil, diagnostic, latency,
                    permission.map { $0(false) ? "Доступ есть" : "Нет доступа к записи экрана" },
                    "Громкость \(volume)%", "Скорость \(Double(speed) / 100)×", automatic ? "Окно Skydive · " + (recognition?.rawValue ?? "") : reviewing ? "Проверка одного окна" : "Захват экрана выключен",
                    continuous ? "До skydive --off" : automatic ? "Осталось \(secondsLeft) с" : reading ? "Тестовые кадры активны" : "Нет источника",
                    limitWarning ? "Достигнуто 80% лимита" : nil,
                    libraryReady ? "Сигналы готовы" : nil,
                    qaActive ? "QA активен" : nil, liveActive ? engineLabel : "Синтез отключён · " + engine.rawValue].compactMap { $0 }.joined(separator: " · ")
        case .access:
            guard let permission, mode == .off, !reviewing else { throw SpeechError.denied }
            return permission(true) ? "Доступ есть" : "Подтвердите доступ macOS и перезапустите сервис"
        case let .limit(n):
            guard mode == .off, !reviewing, let live, let profile = live.profile else { throw SpeechError.denied }
            try live.configure(LiveProfile(nik: profile.nik.id, hope: profile.hope.id, monthly: n))
            return "Месячный лимит · \(n)"
        case .check, .listen, .once, .newOnly:
            if command == .listen && continuous {
                return suspended ? "Пауза · продолжить через skydive --resume" : "Автоозвучка уже включена · до skydive --off"
            }
            guard let startCaptions, !qaActive, mode == .off, !reviewing else { throw SpeechError.denied }
            guard permission?(false) == true else { throw ControlError.permission }
            if command != .check && live != nil {
                guard canStartSpeech else { throw ControlError.profile }
                guard SpokenLanguage.allCases.contains(where: { setting("volume", $0) > 0 }) else { throw ControlError.muted }
            }
            newOnly = command == .newOnly
            try startCaptions(command == .check, command == .once)
            if command == .once { return "Один ответ · до 30 секунд" }
            return command == .check ? "Локальная проверка без отправки" : "Автоозвучка · до skydive --off"
        case .quit:
            guard let quit else { throw SpeechError.denied }
            stop()
            quit()
        case .replay:
            try repeatAudio(1, slow: false)
        case let .volume(percent):
            setVolume(percent)
            if let muteWarning { return muteWarning }
        case .stop: stop()
        case .test: try testSound()
        case let .notify(event, id): try manualSignal(event, id: id)
        }
        return "Готово"
    }
}

private func receive(_ fd: Int32, capacity: Int = 2048) -> Data? {
    var bytes = [UInt8](repeating: 0, count: capacity)
    let length = sv_receive(fd, &bytes, Int32(capacity))
    return length > 0 ? Data(bytes.prefix(Int(length))) : nil
}

private func send(_ packet: Data, to fd: Int32) -> Bool {
    packet.withUnsafeBytes { sv_send(fd, $0.baseAddress, Int32($0.count)) == 0 }
}

package enum CLI {
    package static var directory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("SkydiveVoice-S3")
    }

    package static func run(_ arguments: [String]) -> Int32 {
        guard let name = arguments.first, arguments.count == 1 || name == "dictionary" else {
            print("Команды: status, stats, usage, check, listen, pause, resume, speed-1.2, autostart-on/off/status, once, limit-1…150000, stop, replay, volume-0…100, access, quit, test, notify")
            return 64
        }
        if name == "version" {
            print("sky-relay " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"))
            return 0
        }
        var input = Data()
        if name == "dictionary" {
            guard let json = try? JSONEncoder().encode(Array(arguments.dropFirst())) else { return 64 }
            input = json
        }
        if name == "notify" {
            var bytes = [UInt8](repeating: 0, count: 513)
            let size = sv_input(&bytes, 513)
            guard size > 0 else { print("Ожидается короткое событие JSON"); return 64 }
            input = Data(bytes.prefix(Int(size)))
        }
        do {
            if name == "monitor" { return try monitor() }
            if name == "watch" {
                var last = ""
                while true {
                    let result = try call(name, directory: directory)
                    guard result.hasPrefix("0 ") else { return 1 }
                    if result != last {
                        let line = Date.now.formatted(date: .omitted, time: .standard) + " " + result.dropFirst(2) + "\n"
                        try FileHandle.standardOutput.write(contentsOf: Data(line.utf8))
                        last = result
                    }
                    Thread.sleep(forTimeInterval: 0.25)
                }
            }
            let result = try call(name, input: input, directory: directory)
            if name == "quit", result.hasPrefix("0 ") {
                // Дождаться закрытия старого канала до следующего запуска.
                for _ in 0..<20 {
                    if (try? call("status", directory: directory)) == nil { break }
                    Thread.sleep(forTimeInterval: 0.05)
                }
            }
            print(String(result.dropFirst(2)))
            return result.hasPrefix("0 ") ? 0 : 1
        } catch SpeechError.denied {
            print("Неверная команда или событие")
            return 64
        } catch {
            print("Приложение недоступно или результат неизвестен. Автозапуск и повтор отключены.")
            return 69
        }
    }

    static func call(_ name: String, input: Data = Data(), directory: URL) throws -> String {
        _ = try Command(name, input: input)
        let fd = sv_connect(directory.appendingPathComponent("voice.sock").path)
        guard fd >= 0 else { throw SpeechError.interrupted }
        defer { close(fd) }
        let packet = Data("1 \(DispatchTime.now().uptimeNanoseconds) \(name)\n".utf8) + input
        guard send(packet, to: fd), let data = receive(fd, capacity: 8192), let value = String(data: data, encoding: .utf8)
        else { throw SpeechError.interrupted }
        return value
    }
}

@MainActor package final class LocalServer {
    private let source: DispatchSourceRead
    private let turns: DispatchSourceRead
    private let turnPath: String
    private let lock: Int32
    private let path: String
    private var closed = false

    static func acquireLock(in directory: URL) throws -> Int32 {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else { throw SpeechError.denied }
        let lock = open(directory.appendingPathComponent("owner").path, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw SpeechError.denied }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { close(lock); throw SpeechError.denied }
        return lock
    }

    package init(desk: VoiceDesk, directory: URL = CLI.directory) throws {
        path = directory.appendingPathComponent("voice.sock").path
        lock = try Self.acquireLock(in: directory)
        let listener = sv_listen(path)
        guard listener >= 0 else { close(lock); throw SpeechError.interrupted }
        turnPath = directory.appendingPathComponent(TurnSignal.socketName).path
        let events = sv_listen(turnPath)
        guard events >= 0 else {
            close(listener)
            unlink(path)
            close(lock)
            throw SpeechError.interrupted
        }
        source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: .main)
        turns = DispatchSource.makeReadSource(fileDescriptor: events, queue: .main)
        turns.setCancelHandler { close(events) }
        turns.setEventHandler { [weak desk] in
            let client = sv_accept_turn(events)
            guard client >= 0 else { return }
            guard let desk, desk.codexEnabled else { close(client); return }
            let generation = desk.workflowID
            Task { @MainActor [weak self, weak desk] in
                let digest = await Task.detached {
                    defer { close(client) }
                    let packet = receive(client)
                    if packet != nil { _ = send(Data([1]), to: client) }
                    return packet
                }.value
                guard let self, !self.closed, let desk, generation == desk.workflowID,
                      let digest, digest.count == 32 else { return }
                try? desk.turnEnded(digest)
            }
        }
        source.setCancelHandler { close(listener) }
        source.setEventHandler { [weak self, weak desk] in
            let fd = sv_accept(listener)
            guard fd >= 0 else { return }
            Task { @MainActor [weak self, weak desk] in
                defer { close(fd) }
                let packet = await Task.detached { receive(fd) }.value
                guard let self, !self.closed, let desk, let packet else { return }
                let result: String
                do {
                    let command = try Command(packet: packet)
                    // Ответ должен уйти до NSApp.terminate. Закрытый сокет исключает новые команды.
                    if command == .quit, let quit = desk.quit {
                        desk.stop()
                        self.shutdown()
                        _ = send(Data("0 Готово".utf8), to: fd)
                        quit()
                        return
                    }
                    result = try await "0 " + desk.executeAsync(command)
                }
                catch let error as ControlError { result = "1 " + error.rawValue }
                catch SpeechError.storage { result = "1 Журнал расходов недоступен" }
                catch LoginItemError.unconfirmed {
                    result = "1 macOS не подтвердила изменение автозапуска. Проверьте «Объекты входа» и skydive --autostart status."
                }
                catch SpeechError.duplicate { result = "1 Повтор события" }
                catch { result = "1 Команда отклонена" }
                _ = await Task.detached { send(Data(result.utf8), to: fd) }.value
            }
        }
        turns.resume()
        source.resume()
    }

    package func shutdown() {
        guard !closed else { return }
        closed = true
        turns.cancel()
        unlink(turnPath)
        source.cancel()
        unlink(path)
        close(lock)
    }
}
