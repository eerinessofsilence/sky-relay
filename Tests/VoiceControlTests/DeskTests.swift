import Foundation
import Testing
import Speech
import ReplyRecognition
import SyntheticFrames
@testable import VoiceControl

@MainActor final class Sink: Player {
    var bytes = 0
    var callbacks: [@MainActor @Sendable () -> Void] = []
    var broken = false

    func schedule(_ pcm: Data, played: @escaping @MainActor @Sendable () -> Void) throws {
        guard !broken else { throw SpeechError.player }
        bytes += pcm.count
        callbacks.append(played)
    }

    func finish() {
        while !callbacks.isEmpty { callbacks.removeFirst()() }
    }
    func stop() { callbacks.removeAll() }
}

@MainActor final class Rig {
    let folder: URL
    let settings: UserDefaults
    let ledger: Ledger
    let output = Sink()
    let stream = SimulatedStream()
    var time = Duration.seconds(100)
    let name = "VoiceTests-" + UUID().uuidString
    lazy var desk = fresh()

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(String(name.suffix(12)))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        ledger = Ledger(file: folder.appendingPathComponent("s3.sqlite"))
        settings = try #require(UserDefaults(suiteName: name))
        try ledger.provision(zone: .current)
    }

    func fresh() -> VoiceDesk {
        VoiceDesk(ledger: ledger, defaults: settings, player: output, stream: stream, automated: false,
                  now: { [unowned self] in self.time })
    }

    func clean() {
        desk.stop()
        settings.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(at: folder)
    }

    func waitForAudio() async throws {
        let until = ContinuousClock.now + .seconds(3)
        while output.callbacks.isEmpty && ContinuousClock.now < until {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(!output.callbacks.isEmpty)
    }
}

private actor LostWindow: Input {
    let reader: ReplyReader
    let scene: Scene

    init(session: Session, display: Bool) {
        let window = Scene(session: session)
        scene = window
        reader = ReplyReader(source: window)
        if display { window.state.windows[0].display += 1 }
        else { window.state.windows.removeAll() }
    }

    func read(at time: Duration) throws -> Decision {
        scene.show(try scene.render("Готово"), at: Int(time / .milliseconds(1)))
        return reader.poll()
    }
}

private actor HeldInput: Input {
    var wait: CheckedContinuation<Void, Never>?
    private let window: TestWindow
    init(_ session: Session) { window = TestWindow(session: session) }
    func read(at time: Duration) async throws -> Decision {
        await withCheckedContinuation { wait = $0 }
        return try await window.read(at: time)
    }
    var waiting: Bool { wait != nil }
    func resume() { wait?.resume(); wait = nil }
}

@MainActor struct DeskTests {
    @Test func coldStartAndSettings() async throws {
        let r = try Rig()
        defer { r.clean() }
        let desk = r.desk
        #expect(desk.mode == .off && !desk.reading && !desk.busy)
        desk.configure(timbre: .low, model: .turbo)
        desk.setVolume(65)
        desk.select(.conversation)
        #expect(desk.reading)
        desk.pause(.sleep)
        let restarted = r.fresh()
        #expect(restarted.mode == .off && !restarted.reading)
        #expect(restarted.timbre == .low && restarted.model == .turbo && restarted.volume == 65)
        await restarted.step()
        #expect(r.output.bytes == 0 && r.stream.started == 0)
    }

    @Test func allTransitions() throws {
        let r = try Rig()
        defer { r.clean() }
        let desk = r.desk
        for from in Mode.allCases {
            for to in Mode.allCases {
                desk.select(from)
                desk.select(to)
                #expect(desk.mode == to)
                #expect(desk.reading == (to == .conversation))
                #expect(desk.libraryReady == (to == .quiet || to == .harness))
                #expect(!desk.canReplay && !desk.busy)
            }
        }
        #expect(r.stream.started == 0 && r.output.bytes == 0)
    }

    @Test func recognitionToStop() async throws {
        let r = try Rig()
        defer { r.clean() }
        let desk = r.desk
        desk.select(.conversation)
        #expect(desk.secondsLeft == 120)
        for _ in 0..<3 {
            await desk.step()
            r.time += .milliseconds(250)
        }
        #expect(desk.frames == 3 && desk.recognition == .accepted)
        try await r.waitForAudio()
        #expect(r.stream.started == 1 && r.output.bytes > 0)
        let played = try #require(r.output.callbacks.first)
        desk.stop()
        let bytes = r.output.bytes
        played()
        await desk.step()
        try await Task.sleep(for: .milliseconds(200))
        #expect(!desk.reading && !desk.busy && desk.frames == 0)
        #expect(r.stream.started == 1 && r.output.bytes == bytes && r.output.callbacks.isEmpty)
    }

    @Test func stopDuringRead() async throws {
        let r = try Rig()
        defer { r.clean() }
        var input: HeldInput?
        r.desk.makeInput = { session in
            let source = HeldInput(session)
            input = source
            return source
        }
        r.desk.select(.conversation)
        let held = try #require(input)
        let task = Task { await r.desk.step() }
        while !(await held.waiting) { await Task.yield() }
        r.desk.select(.harness)
        await held.resume()
        await task.value
        #expect(r.desk.mode == .harness && r.desk.frames == 0 && r.stream.started == 0)
    }

    @Test func permissionAndLifetime() async throws {
        let r = try Rig()
        defer { r.clean() }
        let desk = r.desk
        desk.permitted = { false }
        desk.select(.conversation)
        #expect(desk.reason == .permission && !desk.reading)
        desk.permitted = { true }
        desk.select(.conversation)
        desk.permitted = { false }
        await desk.step()
        #expect(desk.reason == .permission && desk.frames == 0)
        desk.permitted = { true }
        desk.select(.conversation)
        r.time += .seconds(120)
        await desk.step()
        #expect(desk.reason == .elapsed && !desk.reading)
        #expect(r.stream.started == 0)
    }

    @Test func lostBindingAndObserverCleanup() async throws {
        let r = try Rig()
        defer { r.clean() }
        var listening = false
        r.desk.observeDevices = { _ in listening = true; return true }
        r.desk.stopObserving = { listening = false }
        for display in [true, false] {
            r.desk.makeInput = { LostWindow(session: $0, display: display) }
            r.desk.select(.conversation)
            #expect(listening)
            await r.desk.step()
            #expect(!listening && r.desk.reason == .window && !r.desk.reading)
        }
        r.desk.observeDevices = { _ in false }
        r.desk.select(.harness)
        #expect(r.desk.mode == .off && r.desk.reason == .audio)
        #expect(r.stream.started == 0)
    }

    @Test func interruptions() async throws {
        let r = try Rig()
        defer { r.clean() }
        for event in [Interruption.audio, .loop, .sleep, .display, .window, .manual] {
            r.desk.select(.conversation)
            r.desk.pause(event)
            await r.desk.step()
            #expect(r.desk.mode == .off && r.desk.reason == event)
            #expect(!r.desk.reading && !r.desk.canReplay)
        }
        r.desk.select(.harness)
        try r.desk.testSound()
        r.desk.pause(.audio)
        #expect(r.output.callbacks.isEmpty)
        #expect(r.stream.started == 0)
    }

    @Test func restrictionsAndQA() async throws {
        let r = try Rig()
        defer { r.clean() }
        let desk = r.desk
        desk.select(.quiet)
        #expect(throws: SpeechError.denied) { try desk.deliver(.passed, id: "skip") }
        try desk.deliver(.blocked, id: "blocked")
        r.output.finish()
        #expect(desk.canReplay)
        desk.replay()
        r.output.finish()
        #expect(r.output.bytes == 28800)
        desk.select(.conversation)
        #expect(throws: SpeechError.denied) { try desk.deliver(.started, id: "attempt") }
        #expect(desk.qaActive && desk.reason == .qa && !desk.reading)
        desk.select(.conversation)
        #expect(!desk.reading)
        desk.select(.harness)
        try desk.deliver(.passed, id: "finished")
        #expect(!desk.qaActive)
        #expect(throws: SpeechError.duplicate) { try desk.deliver(.passed, id: "skip") }
        #expect(throws: SpeechError.duplicate) { try desk.deliver(.passed, id: "finished") }
        await desk.step()
        #expect(desk.frames == 0 && r.stream.started == 0)
    }

    @Test func sampleCompletesAndAccounts() async throws {
        let r = try Rig()
        defer { r.clean() }
        r.desk.configure(timbre: .high, model: .turbo)
        r.desk.select(.sample)
        await r.desk.step()
        try await r.waitForAudio()
        let timeout = ContinuousClock.now + .seconds(3)
        while r.desk.busy && ContinuousClock.now < timeout {
            r.output.finish()
            try await Task.sleep(for: .milliseconds(5))
        }
        await r.desk.step()
        #expect(r.desk.mode == .off && !r.desk.reading && !r.desk.canReplay)
        #expect(r.stream.started == 1 && r.output.bytes == 14400)
        #expect(r.desk.totals[0].contains("345"))
    }

    @Test func missingLibraryAndBrokenPlayer() throws {
        let r = try Rig()
        defer { r.clean() }
        r.desk.makeLibrary = { _ in throw SpeechError.missingPhrase }
        r.desk.select(.quiet)
        #expect(r.desk.reason == .library && !r.desk.libraryReady)
        let other = r.fresh()
        other.select(.harness)
        r.output.broken = true
        #expect(throws: SpeechError.player) { try other.testSound() }
        #expect(other.reason == .playback && other.mode == .off)
        #expect(r.stream.started == 0)
    }
}
