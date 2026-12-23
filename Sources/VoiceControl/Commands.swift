import Foundation
import LocalChannel
import Speech

package enum LoginItemError: Error { case unconfirmed }

enum Command: Equatable, Sendable {
    case status, usage, stop, test, check, listen, once, access, quit, replay
    case volume(Int), limit(Int), speed(Int)
    case stats, pause, resume, autostart(Bool?)
    case notify(Phrase, String)

    init(_ name: String, input: Data) throws {
        guard input.isEmpty || name == "notify" else { throw SpeechError.denied }
        switch name {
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
        case .stats:
            let session = live.flatMap { try? $0.usage() }.map { ["За сеанс · \($0.session) симв."] } ?? []
            return (stats.summary + session + (live?.totals ?? [])).joined(separator: "\n")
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
            return [activeLabel, suspended ? "Пауза · захват приостановлен" : nil, reason?.rawValue, waitingForOutput ? "Жду наушники или прежний аудиовыход" : nil, diagnostic, latency,
                    permission.map { $0(false) ? "Доступ есть" : "Нет доступа к записи экрана" },
                    "Громкость \(volume)%", "Скорость \(Double(speed) / 100)×", automatic ? "Окно Skydive · " + (recognition?.rawValue ?? "") : reviewing ? "Проверка одного окна" : "Захват экрана выключен",
                    continuous ? "До skydive --off" : automatic ? "Осталось \(secondsLeft) с" : reading ? "Тестовые кадры активны" : "Нет источника",
                    limitWarning ? "Достигнуто 80% лимита" : nil,
                    libraryReady ? "Сигналы готовы" : nil,
                    qaActive ? "QA активен" : nil, liveActive ? "ElevenLabs" : "Синтез отключён"].compactMap { $0 }.joined(separator: " · ")
        case .usage: return (["Тестовые символы"] + totals + (live?.configured == true ? ["ElevenLabs · символы"] + (live?.totals ?? []) : ["Реальные запросы · 0"])).joined(separator: "\n")
        case .access:
            guard let permission, mode == .off, !reviewing else { throw SpeechError.denied }
            return permission(true) ? "Доступ есть" : "Подтвердите доступ macOS и перезапустите сервис"
        case let .limit(n):
            guard mode == .off, !reviewing, let live, let profile = live.profile else { throw SpeechError.denied }
            try live.configure(LiveProfile(nik: profile.nik.id, hope: profile.hope.id, monthly: n))
            return "Месячный лимит · \(n)"
        case .check, .listen, .once:
            if command == .listen && continuous {
                return suspended ? "Пауза · продолжить через skydive --resume" : "Автоозвучка уже включена · до skydive --off"
            }
            guard let startCaptions, !qaActive, mode == .off, !reviewing else { throw SpeechError.denied }
            guard permission?(false) == true else { throw SpeechError.denied }
            try startCaptions(command == .check, command == .once)
            if command == .once { return "Один ответ · до 30 секунд" }
            return command == .check ? "Локальная проверка без отправки" : "Автоозвучка · до skydive --off"
        case .quit:
            guard let quit else { throw SpeechError.denied }
            stop()
            quit()
        case .replay:
            guard canReplay else { throw SpeechError.denied }
            replay()
        case let .volume(percent): setVolume(percent)
        case .stop: stop()
        case .test: try testSound()
        case let .notify(event, id): try manualSignal(event, id: id)
        }
        return "Готово"
    }
}

private func receive(_ fd: Int32) -> Data? {
    var bytes = [UInt8](repeating: 0, count: 2048)
    let length = sv_receive(fd, &bytes, 2048)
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
        guard arguments.count == 1, let name = arguments.first else {
            print("Команды: status, stats, usage, check, listen, pause, resume, speed-1.2, autostart-on/off/status, once, limit-1…150000, stop, replay, volume-0…100, access, quit, test, notify")
            return 64
        }
        var input = Data()
        if name == "notify" {
            var bytes = [UInt8](repeating: 0, count: 513)
            let size = sv_input(&bytes, 513)
            guard size > 0 else { print("Ожидается короткое событие JSON"); return 64 }
            input = Data(bytes.prefix(Int(size)))
        }
        do {
            let result = try call(name, input: input, directory: directory)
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
        guard send(packet, to: fd), let data = receive(fd), let value = String(data: data, encoding: .utf8)
        else { throw SpeechError.interrupted }
        return value
    }
}

@MainActor package final class LocalServer {
    private let source: DispatchSourceRead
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
        source = DispatchSource.makeReadSource(fileDescriptor: listener, queue: .main)
        source.setCancelHandler { close(listener) }
        source.setEventHandler { [weak self, weak desk] in
            let fd = sv_accept(listener)
            guard fd >= 0 else { return }
            Task { @MainActor [weak self, weak desk] in
                defer { close(fd) }
                let packet = await Task.detached { receive(fd) }.value
                guard let self, !self.closed, let desk, let packet else { return }
                let result: String
                do { result = try "0 " + desk.execute(Command(packet: packet)) }
                catch LoginItemError.unconfirmed {
                    result = "1 macOS не подтвердила изменение автозапуска. Проверьте «Объекты входа» и skydive --autostart status."
                }
                catch SpeechError.duplicate { result = "1 Повтор события" }
                catch { result = "1 Команда отклонена" }
                _ = send(Data(result.utf8), to: fd)
            }
        }
        source.resume()
    }

    package func shutdown() {
        guard !closed else { return }
        closed = true
        source.cancel()
        unlink(path)
        close(lock)
    }
}
