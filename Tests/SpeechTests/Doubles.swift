import Foundation
import Testing
@testable import ReplyRecognition
import SyntheticFrames
@testable import Speech

let utc = TimeZone(secondsFromGMT: 0)!
let limits = Limits(reply: 500, session: 5000, day: 15000, month: 150000, zone: utc)
let instant = Date(timeIntervalSince1970: 1_700_000_000)
let voiceID = String(repeating: "A", count: 20)

/// Изолированный временный каталог создаётся заново для каждого теста.
final class Scratch {
    let directory: URL
    let ledger: Ledger

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        ledger = Ledger(file: directory.appendingPathComponent("usage.sqlite"))
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        try ledger.provision(zone: utc)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

struct TestKey: KeySource {
    var available = true
    func read() throws -> String {
        guard available else { throw SpeechError.key }
        return UUID().uuidString
    }
}

@MainActor final class Wire: Transport {
    var requests: [URLRequest] = []
    var callbacks: [Receiver] = []
    var cancelled = 0
    var refuse = false

    func start(_ request: URLRequest, voice: Voice, receive: @escaping Receiver) throws -> () -> Void {
        if refuse { throw SpeechError.address }
        requests.append(request)
        callbacks.append(receive)
        return { self.cancelled += 1 }
    }

    func header(_ code: Int = 200, type: String = "audio/pcm", size: Int? = nil, url: URL? = nil) {
        guard let last = requests.last?.url else { Issue.record("Нет POST"); return }
        callbacks.last?(.response(url: url ?? last, status: code, type: type, size: size, reported: 11))
    }
    func push(_ bytes: Data) { callbacks.last?(.bytes(bytes)) }
    func end() { callbacks.last?(.end) }
}

@MainActor final class Output: Player {
    var samples = Data()
    var acknowledgments: [@MainActor @Sendable () -> Void] = []
    var broken = false
    var stops = 0
    func schedule(_ pcm: Data, played: @escaping @MainActor @Sendable () -> Void) throws {
        guard !broken else { throw SpeechError.player }
        samples.append(pcm)
        acknowledgments.append(played)
    }
    func drain() { while !acknowledgments.isEmpty { acknowledgments.removeFirst()() } }
    func stop() { stops += 1; acknowledgments.removeAll() }
}

@MainActor final class Fixture {
    let files: Scratch
    let wire = Wire()
    let output = Output()
    let scene = Scene()
    let voice: Voice
    var time = Duration.seconds(1)
    var verified = true
    let available: Bool

    init(available: Bool = true) throws {
        files = try Scratch()
        voice = try Voice(id: voiceID, model: .flash)
        self.available = available
    }

    lazy var controller = SpeechController(transport: wire, keys: TestKey(available: available),
                                          ledger: files.ledger, player: output,
                                          now: { [unowned self] in self.time }, date: { instant })
    var approval: Approval {
        Approval(session: scene.session, purpose: .conversation(voice, stillVerified: { [unowned self] in
            self.verified
        }), limits: limits)
    }
    func usage() throws -> Usage { try files.ledger.usage(session: scene.session.id, now: instant, zone: utc) }

    func reply() throws -> VerifiedReply {
        let image = try scene.render("Готово")
        let reader = ReplyReader(source: scene) { _ in
            [Line(text: "Готово", confidence: 1, box: CGRect(x: 0.1, y: 0.3, width: 0.8, height: 0.3))]
        }
        scene.show(image, at: 0)
        _ = reader.poll()
        scene.show(image, at: 500)
        return try #require(reader.poll().reply)
    }

    func start() async throws {
        try controller.activate(approval)
        try await controller.speak(reply())
    }
}
