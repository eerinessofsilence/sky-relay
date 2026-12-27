import AppKit
import Testing
import Speech
import SyntheticFrames
import ReplyRecognition
@testable import VoiceControl
@testable import SkydiveVoice

private struct MissingAccess: KeySource {
    func read() throws -> String { throw SpeechError.key }
}

private struct DummyAccess: KeySource {
    func read() throws -> String { UUID().uuidString }
}

@MainActor private final class Endpoint: Transport {
    var requests = [URLRequest]()
    var startedAt: ContinuousClock.Instant?
    var callback: Receiver?
    var stops = 0
    func start(_ request: URLRequest, voice: Voice, receive: @escaping Receiver) throws -> () -> Void {
        startedAt = .now
        requests.append(request)
        callback = receive
        return { self.stops += 1 }
    }
    func finish(_ code: Int = 200) throws {
        let url = try #require(requests.last?.url)
        callback?(.response(url: url, status: code, type: "audio/pcm", size: 2400, reported: 4))
        callback?(.bytes(Data(count: 2400)))
        callback?(.end)
    }
}

@MainActor private final class LiveRig {
    let rig: Rig
    let endpoint = Endpoint()
    let account: LiveAccount
    let profile: LiveProfile
    var desk: VoiceDesk { rig.desk }

    init(monthly: Int = 2000, player: (any Player)? = nil, keys: any KeySource = DummyAccess()) throws {
        rig = try Rig()
        account = LiveAccount(directory: rig.folder.appendingPathComponent("real-test"),
            defaults: rig.settings, transport: endpoint, keys: keys, player: player ?? rig.output)
        profile = try LiveProfile(nik: String(repeating: "N", count: 20),
                                  hope: String(repeating: "H", count: 20), monthly: monthly)
        try account.configure(profile)
        desk.live = account
    }
}

@MainActor struct LiveTests {
    @Test func routingAndSingleDelivery() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        #expect(f.endpoint.requests.isEmpty && d.mode == .off)
        for language in SpokenLanguage.allCases {
            let id = d.workflowID
            let line = LiveLine.example(language)
            await d.speakLive(line, expected: id)
            await d.speakLive(line, expected: id)
            let req = try #require(f.endpoint.requests.last)
            let body = try #require(req.httpBody)
            let content = try #require(try JSONSerialization.jsonObject(with: body) as? [String: String])
            #expect(content == ["text": language.example, "language_code": language.rawValue,
                                "model_id": "eleven_flash_v2_5"])
            #expect(req.url?.host == "api.elevenlabs.io")
            #expect(req.url?.pathComponents.contains(f.profile.voice(language).id) == true)
            #expect(d.liveActive && !d.reading)
            try f.endpoint.finish()
            f.rig.output.finish()
            #expect(d.canReplay)
            let bytes = f.rig.output.bytes
            d.replay()
            f.rig.output.finish()
            #expect(f.rig.output.bytes == bytes + 2400)
            d.stop()
            await d.speakLive(line, expected: id)
            #expect(!d.canReplay && !d.busy && d.mode == .off)
        }
        #expect(f.endpoint.requests.count == 2 && f.rig.stream.started == 0)
        let u = try f.account.usage()
        #expect(u.month == 27 && u.unknown == 0)
        #expect(try f.rig.ledger.usage(session: UUID(), now: Date(), zone: .current).month == 0)
        let status = try d.execute(.usage)
        #expect(status.contains("ElevenLabs") && !status.contains("Реальные запросы · 0"))
        let db = try Data(contentsOf: f.account.file)
        for marker in [f.profile.nik.id, f.profile.hope.id, "Sound check.", "Проверка звука."] {
            #expect(db.range(of: Data(marker.utf8)) == nil)
        }
    }

    @Test func activeStopAndUnknownBudget() async throws {
        let f = try LiveRig(monthly: 15)
        defer { f.rig.clean() }
        let d = f.desk
        await d.speakLive(.example(.russian), expected: d.workflowID)
        let oldCallback = try #require(f.endpoint.callback)
        _ = try d.execute(.stop)
        oldCallback(.bytes(Data(count: 2400)))
        oldCallback(.end)
        #expect(f.endpoint.stops == 1 && f.rig.output.bytes == 0)
        await d.speakLive(.example(.english), expected: d.workflowID)
        #expect(d.reason == .budget)
        #expect(f.endpoint.requests.count == 1)
        #expect(try f.account.usage().unknown == 15)
        try FileManager.default.removeItem(at: f.account.file)
        #expect(throws: SpeechError.storage) { try f.account.configure(f.profile) }
    }

    @Test func qaAndStalePermission() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        #expect(d.beginReview())
        var cancelled = false
        d.onStop = { cancelled = true }
        let old = d.workflowID
        d.setQA(true)
        #expect(cancelled && !d.reviewing)
        await d.speakLive(.example(.english), expected: d.workflowID)
        d.setQA(false)
        await d.speakLive(.example(.english), expected: old)
        await d.speakLive(.example(.english), expected: d.workflowID, verified: { false })
        #expect(f.endpoint.requests.isEmpty)
        await d.speakLive(.example(.english), expected: d.workflowID)
        try f.endpoint.finish(401)
        try await Task.sleep(for: .milliseconds(300))
        #expect(d.reason == .key && !d.liveActive && !d.canReplay)
        #expect(f.endpoint.requests.count == 1 && f.rig.output.bytes == 0)
    }

    @Test func cropAndLanguage() async throws {
        let crop = CGRect(x: 20, y: 60, width: 800, height: 150)
        let scene = Scene()
        for (text, language) in [("В Instagram выбрано 5 из 10", SpokenLanguage.russian),
                                 ("Settings updated.", .english)] {
            let image = try #require(try scene.render(text).cropping(to: crop))
            let reviewed = try await Task.detached { try ReviewedText(crop: image) }.value
            let line = LiveLine.response(reviewed)
            #expect(line.text == text && line.language == language)
            #expect(!String(reflecting: reviewed).contains(text))
        }
        let unsafe = try #require(try scene.render("Пароль 123456").cropping(to: crop))
        await #expect(throws: Status.self) { _ = try await Task.detached { try ReviewedText(crop: unsafe) }.value }
    }

    @Test func localContinuityOnly() throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        f.desk.checkContinuity()
        f.rig.output.finish()
        #expect(f.rig.output.bytes == 96000 && f.desk.canReplay)
        #expect(f.endpoint.requests.isEmpty && f.rig.stream.started == 0)
        #expect(try f.account.usage().month == 0)
    }

    @Test func profileAndCLI() throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        #expect(f.account.configured)
        #expect(try f.desk.execute(.usage).contains("ElevenLabs"))
        for command in ["--menu","menu","setup","setup secret"] {
            #expect(throws: SpeechError.denied) { try Command(command, input: Data()) }
        }
        #expect(f.endpoint.requests.isEmpty)
        #expect(throws: SpeechError.self) { try LiveProfile(nik: "bad", hope: f.profile.hope.id, monthly: 10) }
        #expect(throws: SpeechError.self) { try LiveProfile(nik: f.profile.nik.id, hope: f.profile.nik.id, monthly: 10) }
        #expect(throws: SpeechError.self) { try LiveProfile(nik: f.profile.nik.id, hope: f.profile.hope.id, monthly: 0) }
    }

    @Test func terminalSetupPreservesProfileAndRejectsInvalidVoices() throws {
        let f = try LiveRig(monthly: 567)
        defer { f.rig.clean() }
        var saved = 0
        try CLI.configure(current: f.profile, read: { _ in "" }) { profile, key in
            #expect(profile.nik.id == f.profile.nik.id && profile.hope.id == f.profile.hope.id)
            #expect(profile.monthly == 567 && key.isEmpty)
            saved += 1
        }
        var fields = [f.profile.hope.id, f.profile.nik.id, "dummy"]
        try CLI.configure(current: nil, read: { _ in fields.removeFirst() }) { profile, key in
            #expect(profile.nik.id == f.profile.hope.id && profile.hope.id == f.profile.nik.id)
            #expect(profile.monthly == 30 && key == "dummy")
            saved += 1
        }
        #expect(throws: SpeechError.self) {
            try CLI.configure(current: nil, read: { _ in "bad" }) { _, _ in saved += 1 }
        }
        #expect(throws: SpeechError.denied) {
            try CLI.configure(current: nil, read: { _ in "" }) { _, _ in saved += 1 }
        }
        #expect(saved == 2 && f.endpoint.requests.isEmpty)
    }
}

@Suite(.serialized) @MainActor struct AutoVoiceTests {
    private func panel(_ text: String, twice: Bool = false, offset: Int = 0) throws -> CGImage {
        let canvas = try #require(CGContext(data: nil, width: 900, height: 380, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        canvas.setFillColor(gray: 1, alpha: 1)
        canvas.fillEllipse(in: CGRect(x: 210, y: 310, width: 44, height: 44))
        let scene = try Scene().render(text)
        let crop = try #require(scene.cropping(to: CGRect(x: 12, y: 59, width: 790, height: 92)))
        for y in twice ? [30, 200] : [30] {
            let rect = CGRect(x: 55 + (y == 200 ? offset : 0), y: y, width: 790, height: 92)
            let content: CGImage
            if y == 200 {
                content = try #require(try Scene().render("Old reply.").cropping(to: CGRect(x:12, y:59, width:790, height:92)))
            } else { content = crop }
            canvas.saveGState()
            canvas.addPath(CGPath(roundedRect: rect, cornerWidth: 46, cornerHeight: 46, transform: nil))
            canvas.clip()
            canvas.draw(content, in: rect)
            canvas.restoreGState()
        }
        return try #require(canvas.makeImage())
    }

    @Test func singleBubbleAndExactHope() async throws {
        let good = try panel("Sound check.")
        let two = try panel("Sound check.", twice: true, offset: 40)
        let foreign = try Scene().render("Sound check.")
        for invalid in [two, foreign] {
            await #expect(throws: Caption.Problem.self) { _ = try await Task.detached { try Caption(image: invalid) }.value }
        }
        let caption = try await Task.detached { try Caption(image: good) }.value
        #expect(caption.reply.text == "Sound check.")
        var gate = CaptionGate(hopeOnly: true)
        for text in ["Sound", "Sound check!", "Привет.", "Sound check. Extra."] {
            #expect(!gate.ready(text, bounds: caption.bounds, at: .zero) == true)
            #expect(!gate.ready(text, bounds: caption.bounds, at: .seconds(1)) == true)
        }
        #expect(!gate.ready(caption.reply.text, bounds: caption.bounds, at: .seconds(2)) == true)
        #expect(gate.ready(caption.reply.text, bounds: caption.bounds, at: .seconds(3)) == true)
        #expect(!gate.ready(caption.reply.text, bounds: caption.bounds, at: .seconds(4)) == true)
        let f = try LiveRig(monthly: 12)
        defer { f.rig.clean() }
        let d = f.desk
        let id = d.workflowID
        #expect(d.beginReview() && d.beginAutomatic(expected: id, hopeOnly: true))
        await d.speakCaption(caption.reply, expected: id, verified: { true })
        #expect(f.endpoint.requests.count == 1)
        try f.endpoint.finish()
        f.rig.output.finish()
        await d.speakCaption(caption.reply, expected: id, verified: { true })
        #expect(f.endpoint.requests.count == 1 && d.canReplay)
        #expect(try f.account.usage().month == 12)
        d.stop()
        #expect(!d.automatic && !d.canReplay)
    }

    @Test func conversationChangesAndStop() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        let id = d.workflowID
        #expect(d.beginReview() && d.beginAutomatic(expected: id, hopeOnly: false))
        var gate = CaptionGate(hopeOnly: false)
        for (index, phrase) in ["Выбрано 5 записей.", "Не выбрано 10 записей.", "Sound check."].enumerated() {
            let image = try panel(phrase)
            let caption = try await Task.detached { try Caption(image: image) }.value
            #expect(caption.reply.text == phrase)
            let start = Duration.seconds(index*3)
            #expect(!gate.ready(phrase, bounds: caption.bounds, at: start) == true)
            #expect(!gate.ready(phrase, bounds: caption.bounds, at: start + .milliseconds(349)) == true)
            #expect(gate.ready(phrase, bounds: caption.bounds, at: start + .milliseconds(350)) == true)
            await d.speakCaption(caption.reply, expected: id, verified: { true })
            #expect(f.endpoint.requests.count == index + 1)
            #expect(f.endpoint.requests.last?.url?.pathComponents.contains(f.profile.voice(index == 2 ? .english : .russian).id) == true)
            if index == 2 {
                d.setQA(true)
                try f.endpoint.finish()
                #expect(!d.automatic && !d.busy && !d.canReplay && d.reason == .qa)
                await d.speakCaption(caption.reply, expected: id, verified: { true })
                #expect(f.endpoint.requests.count == 3)
            } else {
                try f.endpoint.finish()
                f.rig.output.finish()
            }
        }
    }
}

extension AutoVoiceTests {
    @Test func noWindowPicker() {
        let display = CGRect(x:0,y:0,width:1470,height:956)
        let hud = CGRect(x:500,y:5,width:397,height:169)
        #expect(SkydiveWindow.isControl(hud, layer:104, display:display))
        #expect(!SkydiveWindow.isControl(hud, layer:102, display:display))
        #expect(!SkydiveWindow.isControl(display, layer:104, display:display))
        #expect(!SkydiveWindow.isControl(hud.offsetBy(dx:0,dy:400), layer:104, display:display))
        #expect(AutoRead.choose([]) == nil)
        #expect(AutoRead.choose([false]) == nil)
        #expect(AutoRead.choose([false,true,false]) == 1)
        #expect(AutoRead.choose([true,true]) == nil)
        #expect(AutoRead.choose([false,false]) == nil)
    }

    @Test func localOnlyAndStoppedRead() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        let image = try panel("Sound check.")
        let caption = try await Task.detached { try Caption(image: image) }.value
        #expect(d.beginReview())
        try await AutoRead.watch(d, localOnly: true, id: d.workflowID, verified: { true },
                                 read: { [caption] })
        let result = try d.execute(.status)
        #expect(result.contains("Плашка подтверждена") && result.contains("Hope"))
        #expect(!result.contains(caption.reply.text) && !d.reviewing && f.endpoint.requests.isEmpty)
        #expect(d.beginReview())
        await #expect(throws: CaptureProblem.self) {
            try await AutoRead.watch(d, localOnly: false, id: d.workflowID, verified: { true },
                                     read: { d.stop(); return [caption] })
        }
        #expect(f.endpoint.requests.isEmpty && !d.automatic)
    }

    @Test func headlessCommands() throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        var calls = [Bool]()
        d.startCaptions = { local, _ in calls.append(local) }
        d.permission = { _ in false }
        #expect(throws: ControlError.permission) { try d.execute(.listen) }
        d.permission = { _ in true }
        d.setQA(true)
        #expect(throws: SpeechError.denied) { try d.execute(.listen) }
        d.setQA(false)
        for name in ["check","listen","volume-35"] {
            _ = try d.execute(Command(name, input: Data()))
        }
        _ = try d.execute(Command("limit-120", input: Data()))
        #expect(f.account.profile?.monthly == 120)
        #expect(calls == [true,false] && d.volume == 35)
        for name in ["limit-0","limit-150001","volume-101","volume--1","listen now","read"] {
            #expect(throws: SpeechError.denied) { try Command(name, input: Data()) }
        }
        #expect(throws: SpeechError.denied) { try Command("listen", input: Data("private".utf8)) }
    }
}

extension AutoVoiceTests {
    @Test func onlyBottomAndNeverHistory() async throws {
        let pair = try panel("Sound check.", twice: true)
        let old = try panel("Old reply.")
        let bottom = try await Task.detached { try Caption(image: pair) }.value
        let history = try await Task.detached { try Caption(image: old) }.value
        let same = try await Task.detached { try Caption(image: pair, previous: bottom) }.value
        let changed = try await Task.detached { try Caption(image: old, previous: same) }.value
        #expect(same.reusedOCR && !changed.reusedOCR)
        #expect(bottom.reply.text == "Sound check.")
        #expect(bottom.history.contains(history.pattern))
        var gate = CaptionGate(hopeOnly: false)
        #expect(gate.ready(bottom, at: .zero) == false)
        #expect(gate.ready(bottom, at: .seconds(1)) == true)
        #expect(gate.ready(history, at: .seconds(2)) == false)
        #expect(gate.ready(history, at: .seconds(3)) == false)
    }
}

extension AutoVoiceTests {
    @Test func onceCompletesOnlyAfterPlayback() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        let image = try panel("Sound check.")
        let caption = try await Task.detached { try Caption(image: image) }.value
        #expect(d.beginReview())
        try await AutoRead.watch(d, localOnly: false, once: true, id: d.workflowID,
            verified: { true }, checkWindow: {
                #expect(d.secondsLeft == 30)
                try f.endpoint.finish()
                f.rig.output.finish()
            }, read: { [caption] })
        #expect(f.endpoint.requests.count == 1 && d.mode == .off)
        #expect(d.diagnostic?.contains("Hope") == true)
    }
}

extension AutoVoiceTests {
    @Test func continuousUntilExplicitOff() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        let id = d.workflowID
        #expect(d.beginReview() && d.beginAutomatic(expected: id, hopeOnly: false))
        for (i, text) in ["Sound check.", "Выбрано 5 записей.", "Не выбрано 10 записей."].enumerated() {
            let image = try panel(text)
            let caption = try await Task.detached { try Caption(image: image) }.value
            f.rig.time += .seconds([0, 121, 86400][i])
            d.updateAutomatic(.accepted)
            try #require(d.automatic)
            await d.speakCaption(caption.reply, expected: id, verified: { true })
            try #require(f.endpoint.requests.count == i + 1)
            try f.endpoint.finish()
            f.rig.output.finish()
            #expect(d.canReplay)
        }
        #expect(try d.execute(.status).contains("--off"))
        _ = try d.execute(.stop)
        #expect(!d.automatic && !d.canReplay && !d.busy && d.workflowID != id)
        #expect(try f.account.usage().unknown == 0)
    }
}

extension AutoVoiceTests {
    @Test func changedAfterBudgetReservation() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        let image = try panel("Sound check.")
        let caption = try await Task.detached { try Caption(image: image) }.value
        let id = d.workflowID
        try #require(d.beginReview() && d.beginAutomatic(expected: id, hopeOnly: false))
        await d.speakCaption(caption.reply, expected: id, current: { false }, verified: { true })
        #expect(f.endpoint.requests.isEmpty && !d.busy)
        let usage = try f.account.usage()
        #expect(usage.unknown == 0 && usage.month == 0)
        d.stop()
    }

    @Test func frameMailbox() throws {
        let frames = WindowFrames(width: 100, height: 60)
        let first = Data(count: 24000)
        frames.accept(first, stride: 400)
        let snapshot = try frames.snapshot()
        frames.accept(first, stride: 400)
        #expect(frames.current(snapshot))
        #expect(frames.expectsImage(.idle) == false && frames.current(snapshot))
        #expect(frames.expectsImage(.suspended) == false && !frames.current(snapshot))
        #expect(throws: Status.waiting) { try frames.snapshot() }
        frames.accept(first, stride: 400)
        let resumed = try frames.snapshot()
        #expect(frames.current(resumed) && !frames.current(snapshot))
        frames.accept(Data(repeating: 255, count: 24000), stride: 400)
        #expect(!frames.current(resumed))
        let latest = try frames.snapshot()
        #expect(frames.expectsImage(.stopped) == false)
        frames.accept(first, stride: 400)
        #expect(!frames.current(latest))
        #expect(throws: CaptureProblem.changed) { try frames.snapshot() }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["S5_PROFILE"] == "1"))
    func overlayLatency() async throws {
        var durations = [Int]()
        for index in 0..<20 {
            let english = index.isMultiple(of: 2)
            let f = try LiveRig()
            defer { f.rig.clean() }
            let d = f.desk
            let image = try darkStack(english: english)
            let stride = 2940 * 4
            let ctx = try #require(CGContext(data:nil, width:2940, height:1912, bitsPerComponent:8,
                bytesPerRow: stride, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: 2000, height: 1200))
            let bytes = try #require(ctx.data)
            try #require(d.beginReview())
            let frames = WindowFrames(width: 2940, height: 1912)
            var cached: Caption?
            let start = ContinuousClock.now
            frames.accept(Data(bytes: bytes, count: stride*1912), stride: stride)
            try await AutoRead.watch(d, localOnly:false, id:d.workflowID, verified:{ true }, checkWindow:{
                let local = start.duration(to: .now)
                try #require(f.endpoint.requests.count == 1)
                let target = english ? f.profile.hope.id : f.profile.nik.id
                #expect(f.endpoint.requests[0].url?.pathComponents.contains(target) == true)
                try await Task.sleep(for: .milliseconds(395))
                try f.endpoint.finish()
                #expect(f.rig.output.bytes == 2400)
                let elapsed = Int(start.duration(to: .now) / .milliseconds(1))
                durations.append(elapsed)
                print("S5 overlay en=\(english) local_ms=\(Int(local / .milliseconds(1))) mock395_ms=\(elapsed)")
                d.stop()
            }, read: {
                guard start.duration(to: .now) < .seconds(8) else { throw CaptureProblem.expired }
                if let cached { return [cached] }
                let image = try frames.snapshot()
                let result = try await Task.detached { try Caption(image: image) }.value
                cached = result
                return [result]
            })
        }
        try #require(durations.count == 20)
        durations.sort()
        print("S5 overlay mock395 n=20 median_ms=\((durations[9]+durations[10])/2) p95_ms=\(durations[18]) max_ms=\(durations[19])")
    }

    @Test func invalidatedBeforeSend() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        let image = try panel("Sound check.")
        let caption = try await Task.detached { try Caption(image: image) }.value
        try #require(d.beginReview())
        var checked = false
        try await AutoRead.watch(d, localOnly: false, id: d.workflowID, verified: { true },
            validate: { checked = true; return false }, read: {
                if checked { d.stop(); throw Status.empty }
                return [caption]
            })
        #expect(checked && f.endpoint.requests.isEmpty)
        #expect(!d.automatic && !d.busy && !d.canReplay)
    }

    @Test func nextReplyReadyOnFirstFrameAfterPlayback() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        let ru = try panel("Выбрано 5 записей.")
        let en = try panel("Sound check.")
        let pair = try await Task.detached { try [Caption(image: ru), Caption(image: en)] }.value
        try #require(d.beginReview())
        var ticks = 0, after = 0
        var finished: ContinuousClock.Instant?
        let start = ContinuousClock.now
        try await AutoRead.watch(d, localOnly: false, id: d.workflowID, verified: { true }, checkWindow: {
            if let finished {
                print("handoff after playback to next busy check: \(finished.duration(to: .now)), frames=\(after)")
                #expect(f.endpoint.requests.count == 2)
                #expect(after == 1)
                d.stop()
                return
            }
            try #require(f.endpoint.requests.count == 1)
            ticks += 1
            if ticks == 1 {
                f.rig.time += .milliseconds(123)
                try f.endpoint.finish()
                let status = try d.execute(.status)
                #expect(status.contains("Кадр → плеер") && status.contains("первые данные 123"))
                #expect(!status.contains(pair[0].reply.text))
            }
            if ticks == 10 { f.rig.output.finish(); finished = .now }
        }, read: {
            guard start.duration(to: .now) < .seconds(10) else { throw CaptureProblem.expired }
            if finished != nil { after += 1 }
            return f.endpoint.requests.isEmpty ? [pair[0]] : pair
        })
        #expect(!d.busy && !d.automatic)
        #expect(d.latency == nil)
    }

    @Test func twoUnpunctuatedVoicesAfterTyping() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        var captions: [Caption] = []
        for text in ["Привет! Рада вас", "Привет! Рада вас видеть", "Glad to see you"] {
            let image = try panel(text)
            let caption = try await Task.detached { try Caption(image: image) }.value
            try #require(caption.reply.text == text)
            captions.append(caption)
        }
        try #require(d.beginReview())
        let start = ContinuousClock.now
        var completed = 0
        try await AutoRead.watch(d, localOnly: false, id: d.workflowID, verified: { true }, checkWindow: {
            completed += 1
            try #require(completed <= 2 && f.endpoint.requests.count == completed)
            let request = f.endpoint.requests[completed-1]
            let body = try #require(request.httpBody)
            let fields = try #require(try JSONSerialization.jsonObject(with: body) as? [String:String])
            #expect(fields["text"] == captions[completed].reply.text)
            let language: SpokenLanguage = completed == 1 ? .russian : .english
            #expect(request.url?.pathComponents.contains(f.profile.voice(language).id) == true)
            try f.endpoint.finish()
            f.rig.output.finish()
            if completed == 2 { d.stop() }
        }, read: {
            let elapsed = start.duration(to: .now)
            guard elapsed < .seconds(10) else { throw CaptureProblem.expired }
            return [captions[elapsed < .milliseconds(700) ? 0 : completed + 1]]
        })
        #expect(completed == 2)
        #expect(try f.account.usage().month == captions.dropFirst().reduce(0) { $0 + $1.reply.text.utf16.count })
    }

    @Test func threeRepliesInOneWatcher() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        var captions: [Caption] = []
        for text in ["Выбрано 5 записей.", "Sound check.", "Не выбрано 10 записей."] {
            let image = try panel(text)
            captions.append(try await Task.detached { try Caption(image: image) }.value)
        }
        #expect(d.beginReview())
        let id = d.workflowID
        let start = ContinuousClock.now
        var index = 0
        try await AutoRead.watch(d, localOnly: false, id: id, verified: { true }, checkWindow: {
            try #require(f.endpoint.requests.count == index + 1)
            let body = try #require(f.endpoint.requests[index].httpBody)
            let fields = try #require(try JSONSerialization.jsonObject(with: body) as? [String:String])
            #expect(fields["text"] == captions[index].reply.text)
            #expect(fields["language_code"] == (index == 1 ? "en" : "ru"))
            try f.endpoint.finish()
            f.rig.output.finish()
            index += 1
            if index == 3 {
                _ = try d.execute(.stop)
            } else {
                f.rig.time += .seconds(121)
                _ = try d.execute(.listen)
                #expect(d.workflowID == id)
            }
        }, read: {
            guard start.duration(to: .now) < .seconds(12) else { throw CaptureProblem.expired }
            return [captions[index]]
        })
        #expect(!d.automatic && !d.busy && !d.canReplay)
        #expect(index == 3 && f.endpoint.requests.count == 3)
        #expect(try f.account.usage().month == captions.reduce(0) { $0 + $1.reply.text.utf16.count })
    }
}

extension AutoVoiceTests {
    private func darkStack(left: Int = 1350, opacity: CGFloat = 0.92, english: Bool = false) throws -> CGImage {
        let canvas = try #require(CGContext(data:nil, width:2000, height:1200, bitsPerComponent:8,
            bytesPerRow:0, space:CGColorSpaceCreateDeviceRGB(),
            bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue))
        let ns = NSGraphicsContext(cgContext: canvas, flipped: false)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = ns
        defer { NSGraphicsContext.restoreGraphicsState() }
        let ru = ["Теперь записей","не пять, а десять.","Проверка завершена."]
        let en = ["This is the first","English answer."]
        for (rect, lines) in [(CGRect(x:left,y:380,width:english ? 552 : 469,height:english ? 193 : 139), english ? ru : en),
                              (CGRect(x:left+2,y:153,width:552,height:193), english ? ["New English answer."] : ru)] {
            canvas.setFillColor(gray:0.118,alpha:opacity)
            canvas.addPath(CGPath(roundedRect:rect,cornerWidth:32,cornerHeight:32,transform:nil))
            canvas.fillPath()
            for (j,line) in lines.enumerated() {
                (line as NSString).draw(at: CGPoint(x:rect.minX+30,y:rect.maxY-56-CGFloat(j)*54),
                    withAttributes:[.font:NSFont.systemFont(ofSize:28),.foregroundColor:NSColor.white])
            }
        }
        return try #require(canvas.makeImage())
    }

    @Test func twoDarkReplies() async throws {
        let image = try darkStack()
        let current = try await Task.detached { try Caption(image:image) }.value
        #expect(current.reply.text == "Теперь записей не пять, а десять. Проверка завершена.")
        #expect(current.history.count == 1)
        let nextImage = try darkStack(english: true)
        let next = try await Task.detached { try Caption(image: nextImage, previous: current) }.value
        var gate = CaptionGate(hopeOnly: false)
        #expect(gate.ready(current, at: .zero) == false)
        #expect(gate.ready(current, at: .seconds(1)) == true)
        #expect(gate.ready(next, at: .seconds(2)) == false)
        #expect(gate.ready(next, at: .seconds(3)) == true)
        #expect(LiveLine.response(next.reply).language == .english)
        #expect(gate.ready(current, at: .seconds(4)) == false)
        #expect(gate.ready(current, at: .seconds(5)) == false)
        for variant in [try darkStack(left: 10), try darkStack(opacity:0.5)] {
            let moved = try await Task.detached { try Caption(image:variant) }.value
            #expect(moved.reply.text == current.reply.text)
        }
        for unsafe in [try darkStack(left: -5)] {
            await #expect(throws: Caption.Problem.self) { _ = try await Task.detached { try Caption(image:unsafe) }.value }
        }
    }
}

extension AutoVoiceTests {
    @Test func stackedRepliesPlayInOrderThenReappear() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        let scene = OverlayTests()
        var repeated = scene.column[0]
        repeated.y = 90
        let images = try [scene.layer(scene.column), scene.layer(scene.column + [repeated]),
                          scene.layer([]), scene.layer([scene.column[0]])]
        let frames = try await Task.detached {
            try images.map { try Caption.column(image: $0) }
        }.value
        let texts = ["Кот спит", "Пёс бежит", "Лес шумит", "Кот спит", "Кот спит"]
        try #require(frames.map { $0.map(\.reply.text) } ==
                     [Array(texts.prefix(3)), Array(texts.prefix(4)), [], [texts[0]]])
        let start = ContinuousClock.now
        var sent = 0, tick = 0
        var hidden: ContinuousClock.Instant?
        try #require(d.beginReview())
        try await AutoRead.watch(d, localOnly: false, id: d.workflowID, verified: { true }, checkWindow: {
            try #require(sent < texts.count && f.endpoint.requests.count == min(3, sent + 1))
            if tick == 0 {
                if sent < 3 {
                    let request = f.endpoint.requests[sent]
                    let body = try #require(request.httpBody)
                    let fields = try #require(try JSONSerialization.jsonObject(with: body) as? [String:String])
                    #expect(fields["text"] == texts[sent])
                    #expect(request.url?.pathComponents.contains(f.profile.nik.id) == true)
                    try f.endpoint.finish()
                    if sent == 1 || sent == 2 { #expect(d.queuedTime > .zero) }
                } else {
                    #expect(d.latency?.contains("кэш") == true)
                }
                #expect(f.rig.output.bytes == (sent + 1) * 2400)
            }
            // До окончания звука, даже после конца HTTP, второго POST нет.
            tick += 1
            guard tick == 4 else { return }
            f.rig.output.finish()
            sent += 1
            tick = 0
            if sent == 4 { hidden = .now }
            if sent == texts.count { d.stop() }
        }, read: {
            guard start.duration(to: .now) < .seconds(10) else { throw CaptureProblem.expired }
            if let hidden { return frames[hidden.duration(to: .now) < .milliseconds(450) ? 2 : 3] }
            return frames[sent < 1 ? 0 : 1]
        })
        #expect(f.endpoint.requests.count == 3 && sent == 5)
        #expect(d.stats.hits == 2 && d.stats.starts == 5 && d.stats.saved == 16)
        #expect(try f.account.usage().month == texts.prefix(3).reduce(0) { $0 + $1.utf16.count })
    }

    @Test func stopDuringQueueAndUnsentReservation() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        let scene = OverlayTests()
        let image = try scene.layer(scene.column)
        let column = try await Task.detached { try Caption.column(image: image) }.value
        try #require(column.map(\.reply.text) == scene.column.flatMap(\.lines))
        let start = ContinuousClock.now
        var reservations = 0
        try #require(d.beginReview())
        try await AutoRead.watch(d, localOnly: false, id: d.workflowID, verified: { true }, checkWindow: {
            d.stop()
            try f.endpoint.finish()
        }, current: {
            reservations += 1
            return reservations > 1
        }, read: {
            guard start.duration(to: .now) < .seconds(5) else { throw CaptureProblem.expired }
            return column
        })
        #expect(reservations == 2 && f.endpoint.requests.count == 1)
        #expect(f.rig.output.bytes == 0 && !d.busy && !d.automatic)
        #expect(try f.account.usage().month == column[0].reply.text.utf16.count)
    }
}

extension AutoVoiceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["S5_PROFILE"] == "1"))
    func russianCaptionLatency() async throws {
        let scene = OverlayTests()
        let samples = try [scene.layer([scene.wrapped]), scene.layer(scene.column)]
        var local = [Int](), playback = [Int]()
        for index in 0..<20 {
            let f = try LiveRig()
            defer { f.rig.clean() }
            let d = f.desk
            try #require(d.beginReview())
            let image = samples[index%2]
            var cached: [Caption]?
            let start = ContinuousClock.now
            try await AutoRead.watch(d, localOnly: false, id: d.workflowID, verified: { true }, checkWindow: {
                let sent = try #require(f.endpoint.startedAt)
                try #require(f.endpoint.requests.count == 1)
                let body = try #require(f.endpoint.requests[0].httpBody)
                let fields = try #require(try JSONSerialization.jsonObject(with: body) as? [String:String])
                #expect(fields["text"] == (index%2 == 0 ? scene.wrapped.lines.joined(separator: " ") : scene.column[0].lines[0]))
                local.append(Int(start.duration(to: sent) / .milliseconds(1)))
                let delay = Duration.milliseconds(395) - sent.duration(to: .now)
                if delay > .zero { try await Task.sleep(for: delay) }
                try f.endpoint.finish()
                try #require(f.rig.output.bytes == 2400)
                playback.append(Int(start.duration(to: .now) / .milliseconds(1)))
                d.stop()
            }, read: {
                guard start.duration(to: .now) < .seconds(5) else { throw CaptureProblem.expired }
                if let cached { return cached }
                let result = try await Task.detached { try Caption.column(image: image) }.value
                cached = result
                return result
            })
        }
        try #require(playback.count == 20 && local.count == 20)
        for (name, series) in [("local", local), ("mock395", playback)] {
            let ms = series.sorted()
            print("S5 russian \(name) n=20 median_ms=\((ms[9]+ms[10])/2) p95_ms=\(ms[18]) max_ms=\(ms[19])")
        }
    }
}

extension AutoVoiceTests {
    @Test func reconnectKeepsSessionAndDropsLostQueue() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        let scene = OverlayTests()
        let image = try scene.layer(scene.column)
        let column = try await Task.detached { try Caption.column(image: image) }.value
        try #require(column.map(\.reply.text) == scene.column.flatMap(\.lines))
        try #require(d.beginReview())
        let id = d.workflowID
        var passes = 0
        var session: UUID?
        let start = ContinuousClock.now
        try await AutoRead.follow(d, localOnly: false, once: false, id: id) { queue in
            passes += 1
            try #require(passes <= 4 && d.continuous && !d.busy)
            if passes == 1 {
                session = f.account.lastSession
                throw CaptureProblem.missing
            }
            #expect(f.account.lastSession == session && d.workflowID == id)
            if passes == 3 { throw CaptureProblem.missing }
            let current = passes == 2 ? column : [column[0], column[2]]
            try await AutoRead.watch(d, localOnly: false, id: id, queue: queue, verified: { true }, checkWindow: {
                let body = try #require(f.endpoint.requests.last?.httpBody)
                let fields = try #require(try JSONSerialization.jsonObject(with: body) as? [String:String])
                #expect(fields["text"] == (passes == 2 ? "Кот спит" : "Лес шумит"))
                try f.endpoint.finish()
                f.rig.output.finish()
                if passes == 2 { throw CaptureProblem.changed }
                _ = try d.execute(.stop)
            }, read: {
                guard start.duration(to: .now) < .seconds(6) else { throw CaptureProblem.expired }
                return current
            })
        }
        #expect(passes == 4 && f.endpoint.requests.count == 2)
        #expect(try f.account.usage().month == 17)
        #expect(!d.automatic && !d.busy && d.workflowID != id)
    }

    @Test func stopWhileWaitingAndPermissionLoss() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        try #require(d.beginReview())
        var passes = 0
        try await AutoRead.follow(d, localOnly: false, once: false, id: d.workflowID) { _ in
            passes += 1
            if passes == 2 { d.stop() }
            throw CaptureProblem.missing
        }
        #expect(passes == 2 && !d.continuous && !d.busy)
        try #require(d.beginReview())
        await #expect(throws: CaptureProblem.permission) {
            try await AutoRead.follow(d, localOnly: false, once: false, id: d.workflowID) { _ in
                throw CaptureProblem.permission
            }
        }
        d.stop()
        #expect(f.endpoint.requests.isEmpty)
    }
}


extension AutoVoiceTests {
    @Test func lostWindowDuringPostNeverRetries() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        let image = try panel("Sound check.")
        let caption = try await Task.detached { try Caption(image: image) }.value
        try #require(d.beginReview())
        let id = d.workflowID
        var attached = 0
        let start = ContinuousClock.now
        try await AutoRead.follow(d, localOnly: false, once: false, id: id) { queue in
            attached += 1
            try #require(attached <= 2)
            if attached == 2 {
                #expect(d.busy && !d.canReplay && d.continuous)
                try f.endpoint.finish()
                #expect(f.rig.output.bytes == 2400)
                f.rig.output.finish()
                #expect(d.canReplay && !d.busy)
                #expect(queue.observe([caption], at: .zero) == nil)
                #expect(queue.observe([caption], at: .seconds(2)) == nil)
                d.stop()
                return
            }
            try await AutoRead.watch(d, localOnly: false, id: id, queue: queue, verified: { true },
                checkWindow: { throw CaptureProblem.changed }, read: {
                    guard start.duration(to: .now) < .seconds(5) else { throw CaptureProblem.expired }
                    return [caption]
                })
        }
        #expect(f.endpoint.requests.count == 1 && f.endpoint.stops == 0)
        #expect(try f.account.usage().unknown == 0)
    }
}

extension AutoVoiceTests {
    @Test func outputSwitchKeepsSessionAndPaidReply() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        let id = d.workflowID
        let image = try panel("Sound check.")
        let caption = try await Task.detached { try Caption(image: image) }.value
        try #require(d.beginReview() && d.beginAutomatic(expected: id, hopeOnly: false))
        let session = f.account.lastSession
        await d.speakCaption(caption.reply, expected: id, verified: { true })
        d.outputChanged()
        d.outputChanged()
        try f.endpoint.finish()
        #expect(d.continuous && d.waitingForOutput && d.workflowID == id && d.busy)
        #expect(try d.execute(.status).contains("Жду наушники"))
        #expect(f.rig.output.bytes == 0 && f.endpoint.requests.count == 1)
        #expect(d.reconnectOutput(expected: id))
        #expect(f.rig.output.bytes == 2400)
        f.rig.output.finish()
        #expect(d.canReplay && !d.waitingForOutput && f.account.lastSession == session)
        d.outputChanged()
        await d.speakCaption(caption.reply, expected: id, verified: { true })
        #expect(!d.canReplay && f.endpoint.requests.count == 1)
        d.stop()
        _ = d.reconnectOutput(expected: id)
        #expect(!d.automatic && !d.waitingForOutput && !d.canReplay)
        #expect(try f.account.usage().month == 12)
    }

    @Test func privateAudioRoute() {
        let original = OutputRoute(uid: "original", headphones: false)
        let headset = OutputRoute(uid: "new headphones", headphones: true)
        let speaker = OutputRoute(uid: "speaker", headphones: false)
        #expect(original.allows(original))
        #expect(original.allows(headset))
        #expect(!original.allows(speaker))
        #expect(!headset.allows(speaker))
        #expect(!headset.allows(OutputRoute(uid: headset.uid, headphones: false)))
    }
}

extension AutoVoiceTests {
    @Test func onlyConfirmedReplacementInterrupts() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        let image = try panel("Sound check.")
        let next = try panel("Новый ответ.")
        let pair = try await Task.detached { try [Caption(image: image), Caption(image: next)] }.value
        try #require(d.beginReview())
        let start = ContinuousClock.now
        var first: ContinuousClock.Instant?
        var late: (@MainActor @Sendable () -> Void)?
        var validated = 0
        try await AutoRead.watch(d, localOnly: false, id: d.workflowID, verified: { true }, checkWindow: {
            if first == nil {
                try f.endpoint.finish()
                try #require(f.rig.output.callbacks.count == 1)
                late = f.rig.output.callbacks[0]
                first = .now
            } else if f.endpoint.requests.count == 2 {
                try #require(validated == 3 && f.rig.output.callbacks.isEmpty)
                #expect(first!.duration(to: .now) >= .milliseconds(850))
                try f.endpoint.finish()
                late?()
                #expect(d.busy && f.rig.output.callbacks.count == 1)
                f.rig.output.finish()
                d.stop()
            }
        }, validate: {
            validated += 1
            if validated == 2 {
                #expect(f.rig.output.callbacks.count == 1)
                return false
            }
            return true
        }, read: {
            guard start.duration(to: .now) < .seconds(4) else { throw CaptureProblem.expired }
            guard let first else { return [pair[0]] }
            try #require(f.rig.output.callbacks.count == 1)
            let time = first.duration(to: .now)
            if time < .milliseconds(250) { return [] }
            if time < .milliseconds(350) { return [pair[1]] }
            if time < .milliseconds(550) { return [] }
            return [pair[1]]
        })
        #expect(f.endpoint.requests.count == 2 && !d.busy)
        #expect(try f.account.usage().unknown == 0)
    }
}

extension AutoVoiceTests {
    @Test func pauseDuringStreamAndRouteChange() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        let image = try panel("Sound check.")
        let c = try await Task.detached { try Caption(image: image) }.value
        let id = d.workflowID
        try #require(d.beginReview() && d.beginAutomatic(expected: id, hopeOnly: false))
        var pauses = 0
        d.onPause = { pauses += 1 }
        await d.speakCaption(c.reply, expected: id, verified: { true })
        _ = try d.execute(.pause)
        _ = try d.execute(.pause)
        try f.endpoint.finish()
        #expect(f.rig.output.bytes == 0 && pauses == 1 && d.busy)
        #expect(try d.execute(.status).contains("Пауза"))
        d.outputChanged()
        #expect(d.reconnectOutput(expected: id))
        #expect(d.suspended && f.rig.output.bytes == 0)
        let ignored = await d.speakCaption(c.reply, expected: id, replacing: true, verified: { true })
        #expect(!ignored)
        _ = try d.execute(.resume)
        _ = try d.execute(.resume)
        #expect(f.rig.output.bytes == 2400 && f.endpoint.requests.count == 1)
        f.rig.output.finish()
        #expect(d.stats.starts == 1 && d.stats.requests == 1)
        let details = try d.execute(.stats)
        #expect(details.contains("Месяц · 12") && !details.contains(c.reply.text))
        _ = try d.execute(.pause)
        #expect(!d.canReplay)
        _ = try d.execute(.stop)
        #expect(throws: SpeechError.denied) { try d.execute(.resume) }
        #expect(d.stats.starts == 1 && !d.suspended && !d.busy)
    }

    @Test func pauseDiscardsFrameInFlight() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        let image = try panel("Sound check.")
        let caption = try await Task.detached { try Caption(image: image) }.value
        try #require(d.beginReview())
        let id = d.workflowID
        var count = 0
        try await AutoRead.follow(d, localOnly: false, once: false, id: id) { queue in
            count += 1
            if count == 2 {
                #expect(!d.suspended && d.continuous && f.endpoint.requests.isEmpty)
                d.stop()
                return
            }
            try await AutoRead.watch(d, localOnly: false, id: id, queue: queue, verified: { true },
                validate: {
                    _ = try d.execute(.pause)
                    _ = try d.execute(.resume)
                    return true
                }, read: { [caption] })
        }
        #expect(count == 2 && f.rig.output.bytes == 0)
    }

    @Test func cacheRequiresCompletedPlaybackCurrentFrameAndSameSession() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        let image = try panel("Sound check.")
        let c = try await Task.detached { try Caption(image: image) }.value
        let id = d.workflowID
        try #require(d.beginReview() && d.beginAutomatic(expected: id, hopeOnly: false))
        await d.speakCaption(c.reply, expected: id, verified: { true })
        try f.endpoint.finish()
        // Прерываем до подтверждения плеера. Незавершённый звук не попадает в кэш.
        await d.speakCaption(c.reply, expected: id, replacing: true, verified: { true })
        try #require(f.endpoint.requests.count == 2)
        try f.endpoint.finish()
        f.rig.output.finish()
        let stale = await d.speakCaption(c.reply, expected: id, current: { false }, verified: { true })
        #expect(!stale && !d.busy)
        _ = try d.execute(.speed(120))
        await d.speakCaption(c.reply, expected: id, verified: { true })
        try #require(d.busy && d.stats.hits == 1 && f.endpoint.requests.count == 2)
        f.rig.output.finish()
        d.replay()
        f.rig.output.finish()
        #expect(d.stats.hits == 1 && d.stats.starts == 3)
        d.stop()
        try #require(d.beginReview() && d.beginAutomatic(expected: d.workflowID, hopeOnly: false))
        await d.speakCaption(c.reply, expected: d.workflowID, verified: { true })
        #expect(d.stats.hits == 0 && f.endpoint.requests.count == 3)
        try f.endpoint.finish()
        f.rig.output.finish()
        #expect(try f.account.usage().month == 36)
        d.stop()
    }
}

extension AutoVoiceTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["S5_PROFILE"] == "1"))
    func longCaptionLatency() async throws {
        let scene = OverlayTests()
        let lines = scene.longLines
        let text = lines.joined(separator: " ")
        let images = try [nil, NSColor.darkGray].map { fill in
            try scene.layer([.init(lines: lines, y: 90, font: 32, fill: fill, spacing: 5)])
        }
        var latency = [Int]()
        for i in 0..<20 {
            let sink = ProfilePlayer()
            let f = try LiveRig(player: sink)
            defer { f.rig.clean() }
            let d = f.desk
            try #require(d.beginReview())
            let start = ContinuousClock.now
            let image = images[i % images.count]
            var cached: [Caption]?
            try await AutoRead.watch(d, localOnly: false, id: d.workflowID, verified: { true }, checkWindow: {
                let sent = try #require(f.endpoint.startedAt)
                try #require(f.endpoint.requests.count == 1)
                let body = try #require(f.endpoint.requests[0].httpBody)
                let fields = try #require(try JSONSerialization.jsonObject(with: body) as? [String:String])
                #expect(fields["text"] == text)
                let delay = Duration.milliseconds(750) - sent.duration(to: .now)
                if delay > .zero { try await Task.sleep(for: delay) }
                let url = try #require(f.endpoint.requests.first?.url)
                f.endpoint.callback?(.response(url: url, status: 200, type: "audio/pcm", size: 96_000, reported: nil))
                for _ in 0..<8 {
                    f.endpoint.callback?(.bytes(Data(count: 12_000)))
                    try await Task.sleep(for: .milliseconds(25))
                }
                f.endpoint.callback?(.end)
                let first = try #require(sink.first)
                try #require(d.stats.starts == 1)
                latency.append(Int(start.duration(to: first) / .milliseconds(1)))
                sink.finish()
                #expect(sink.total == 96_000 && sink.last == 1)
                d.stop()
            }, read: {
                guard start.duration(to: .now) < .seconds(6) else { throw CaptureProblem.expired }
                if let cached { return cached }
                let captions = try await Task.detached { try Caption.column(image: image) }.value
                cached = captions
                return captions
            })
        }
        try #require(latency.count == 20)
        let ms = latency.sorted()
        print("S5 long chars=\(text.utf16.count) mock750 n=20 median_ms=\((ms[9]+ms[10])/2) p95_ms=\(ms[18]) max_ms=\(ms[19])")
    }
}

extension AutoVoiceTests {
    @Test func ambiguousSourceWaitsThenReattachesUntilOff() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        let image = try panel("Sound check.")
        let caption = try await Task.detached { try Caption(image: image) }.value
        try #require(d.beginReview())
        let id = d.workflowID
        var attempts = 0
        var session: UUID?
        try await AutoRead.follow(d, localOnly: false, once: false, id: id) { queue in
            attempts += 1
            try #require(attempts <= 6 && d.continuous && d.workflowID == id)
            if attempts == 1 { session = f.account.lastSession }
            #expect(f.account.lastSession == session)
            if attempts <= 2 {
                #expect(f.endpoint.requests.isEmpty)
                throw CaptureProblem.source
            }
            if attempts == 3 {
                let start = ContinuousClock.now
                try await AutoRead.watch(d, localOnly: false, id: id, queue: queue, verified: { true },
                    checkWindow: {
                        try f.endpoint.finish()
                        f.rig.output.finish()
                        throw CaptureProblem.source
                    }, read: {
                        guard start.duration(to: .now) < .seconds(4) else { throw CaptureProblem.expired }
                        return [caption]
                    })
            }
            if attempts == 4 { throw CaptureProblem.source }
            if attempts == 5 {
                #expect(queue.observe([caption], at: .zero) == nil)
                #expect(queue.observe([caption], at: .seconds(2)) == nil)
                throw CaptureProblem.source
            }
            _ = try d.execute(.stop)
            throw CaptureProblem.source
        }
        #expect(attempts == 6 && !d.continuous && f.endpoint.requests.count == 1)
        #expect(try f.account.usage().month == 12)
    }

    @Test func ambiguousSourceStillEndsOneShotChecks() async throws {
        for local in [true, false] {
            let f = try LiveRig()
            defer { f.rig.clean() }
            try #require(f.desk.beginReview())
            await #expect(throws: CaptureProblem.source) {
                try await AutoRead.follow(f.desk, localOnly: local, once: !local, id: f.desk.workflowID) { _ in
                    throw CaptureProblem.source
                }
            }
            #expect(f.endpoint.requests.isEmpty)
        }
    }
}

extension AutoVoiceTests {
    @Test func mixedLayoutReadsNewPanelsOnceInArrivalOrder() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let scene = OverlayTests()
        let blocks = scene.spread
        let numbers = OverlayTests.Label(lines: ["Осталось не 5, а 15 минут"], x: 567, y: 594,
                                        font: 36, color: .black, fill: .yellow, weight: .medium)
        let chronological = [blocks[0], blocks[1], numbers, blocks[4], blocks[2], blocks[3], blocks[5]]
        let images = try [1, 2, 3, 4, 7].map { try scene.layer(Array(chronological.prefix($0))) }
        let snapshots = try await Task.detached {
            var previous = [Caption]()
            return try images.map { image in
                let batch = try Caption.scan(image: image, previous: previous)
                previous = batch.captions
                return batch
            }
        }.value
        try #require(snapshots.allSatisfy { $0.rejected.isEmpty })
        let desk = f.desk
        try #require(desk.beginReview())
        let start = ContinuousClock.now
        let expected = chronological.map { $0.lines.joined(separator: " ") }
        var heard = 0
        try await AutoRead.watch(desk, localOnly: false, id: desk.workflowID, verified: { true }, checkWindow: {
            try #require(f.endpoint.requests.count == heard + 1 && heard < expected.count)
            let request = f.endpoint.requests[heard]
            let body = try #require(request.httpBody)
            let fields = try #require(try JSONSerialization.jsonObject(with: body) as? [String:String])
            #expect(fields["text"] == expected[heard])
            #expect(fields["language_code"] == "ru")
            try f.endpoint.finish()
            try #require(f.rig.output.callbacks.count == 1)
            f.rig.output.finish()
            heard += 1
            if heard == expected.count { desk.stop() }
        }, read: {
            guard start.duration(to: .now) < .seconds(9) else { throw CaptureProblem.expired }
            return snapshots[min(heard, snapshots.count - 1)].captions
        })
        #expect(heard == 7 && desk.stats.starts == 7)
        #expect(try f.account.usage().month == expected.reduce(0) { $0 + $1.utf16.count })
    }
}

extension AutoVoiceTests {
    @Test func auditUsageAfterProfileLoss() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        await f.desk.speakLive(.example(.english), expected: f.desk.workflowID)
        f.desk.stop()
        f.rig.settings.removeObject(forKey: "nikID")
        #expect(try f.desk.execute(.usage).contains("Неопределённо за все периоды · 12"))
    }
}

extension AutoVoiceTests {
    @Test func recheckOwnerAndOutputBeforeCommit() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let image = try OverlayTests().layer([.init()])
        let c = try await Task.detached { try Caption(image: image) }.value
        let desk = f.desk
        let id = desk.workflowID
        try #require(desk.beginReview() && desk.beginAutomatic(expected: id, hopeOnly: false))
        let sent = await desk.speakCaption(c.reply, expected: id, revalidate: { false }, verified: { true })
        #expect(!sent && f.endpoint.requests.isEmpty)
        let changed = await desk.speakCaption(c.reply, expected: id, revalidate: {
            desk.routeReady = { false }
            return true
        }, verified: { true })
        #expect(!changed && f.endpoint.requests.isEmpty)
        #expect(try f.account.usage().month == 0)
        desk.stop()
        try #require(desk.beginReview())
        #expect(!desk.beginAutomatic(expected: desk.workflowID, hopeOnly: false, once: true))
        #expect(desk.reason == .audio && !desk.automatic)
    }

    @Test func paddingIsNotNewContent() throws {
        let frames = WindowFrames(width: 100, height: 60)
        let data = Data(count: 400 * 60)
        frames.accept(data, stride: 400)
        let old = try frames.snapshot()
        var padded = Data(count: 416 * 60)
        padded[411] = 100
        frames.accept(padded, stride: 416)
        #expect(frames.current(old))
        padded[416 * 59 + 399] = 150
        frames.accept(padded, stride: 416)
        #expect(!frames.current(old))
    }

    @Test func uncertainTailSuppressesStartupReplay() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let scene = OverlayTests()
        let image = try scene.layer([.init()])
        let c = try await Task.detached { try Caption(image: image) }.value
        let d = f.desk
        try #require(d.beginReview() && d.beginAutomatic(expected: d.workflowID, hopeOnly: false))
        await d.speakCaption(c.reply, expected: d.workflowID, verified: { true })
        d.stop()
        #expect(try f.account.usage().lastUnsettled)
        let second = f.rig.fresh()
        second.live = f.account
        try #require(second.beginReview())
        try await AutoRead.follow(second, localOnly: false, once: false, id: second.workflowID) { q in
            #expect(q.observe([c], at: .zero) == nil)
            #expect(q.observe([c], at: .seconds(3)) == nil)
            second.stop()
        }
        #expect(f.endpoint.requests.count == 1)
    }
}

@MainActor private final class ProfilePlayer: BufferedPlayer {
    var first: ContinuousClock.Instant?
    var total = 0
    var last = 0
    private var callbacks: [@MainActor @Sendable () -> Void] = []

    func enqueue(_ pcm: Data, final: Bool, played: @escaping @MainActor @Sendable () -> Void) {
        if first == nil { first = .now }
        total += pcm.count
        if final { last += 1 }
        callbacks.append(played)
    }

    func finish() { while !callbacks.isEmpty { callbacks.removeFirst()() } }
    func stop() { callbacks.removeAll() }
}

extension AutoVoiceTests {
    @Test func mutedVoiceDoesNotBlockOtherLanguageOrReserve() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let desk = f.desk
        let image = try OverlayTests().layer([.init(lines: ["Снег идёт."], y: 650), .init()])
        let batch = try await Task.detached { try Caption.column(image: image) }.value
        try #require(batch.count == 2)
        _ = try desk.execute(.voiceVolume(.russian, 0))
        try #require(desk.beginReview())
        let since = ContinuousClock.now
        try await AutoRead.watch(desk, localOnly: false, id: desk.workflowID, verified: { true },
            checkWindow: {
                try f.endpoint.finish()
                #expect(f.endpoint.requests.first?.url?.pathComponents.contains(f.profile.hope.id) == true)
                _ = try desk.execute(.clearCache)
                f.rig.output.finish()
                #expect(!desk.canReplay)
                desk.stop()
            }, read: {
                guard since.duration(to: .now) < .seconds(4) else { throw CaptureProblem.expired }
                return batch
            })
        #expect(f.endpoint.requests.count == 1)
        #expect(try f.account.usage().month == 12)
    }
}

extension AutoVoiceTests {
    private func freshCaption(_ phrase: String) async throws -> Caption {
        let image = try panel(phrase)
        return try await Task.detached { try Caption(image: image) }.value
    }

    @Test func v14LocalNeedsNoAccountAndOffCancelsRender() async throws {
        let r = try Rig()
        defer { r.clean() }
        let d = r.desk
        let id = d.workflowID
        let c = try await freshCaption("Sound check.")
        _ = try d.execute(.engine(.local))
        try #require(d.live == nil && d.canStartSpeech && d.startsLocally)
        try #require(d.beginReview() && d.beginAutomatic(expected: id, hopeOnly: false))
        #expect(throws: SpeechError.denied) { try d.execute(.engine(.elevenlabs)) }
        d.renderer = { text, language in
            #expect(language == .english && text == "Sound check.")
            return Data(count: 2400)
        }
        let stale = await d.speakCaption(c.reply, expected: id, current: { false }, verified: { true })
        #expect(!stale && !d.busy)
        await d.speakCaption(c.reply, expected: id, verified: { true })
        try await r.waitForAudio()
        r.output.finish()
        await d.speakCaption(c.reply, expected: id, verified: { true })
        r.output.finish()
        #expect(d.stats.deviceStarts == 2 && d.stats.hits == 1 && d.stats.saved == 0)
        #expect(d.stats.requests == 0 && r.stream.started == 0)
        _ = try d.execute(.clearCache)
        d.renderer = { _, _ in
            try? await Task.sleep(for: .milliseconds(80))
            return Data(count: 2400)
        }
        await d.speakCaption(c.reply, expected: id, verified: { true })
        d.stop()
        try await Task.sleep(for: .milliseconds(100))
        #expect(r.output.bytes == 4800 && !d.canReplay && !d.busy)
    }

    @Test func v14FallbackIsStickyOnlyOnDefiniteRefusal() async throws {
        let c = try await freshCaption("Sound check.")
        for reason: SpeechError in [.provider(401, .payment), .offline, .interrupted, .timeout] {
            let f = try LiveRig()
            defer { f.rig.clean() }
            let d = f.desk
            let id = d.workflowID
            _ = try d.execute(.engine(.auto))
            d.renderer = { _, _ in Data(count: 2400) }
            try #require(d.beginReview() && d.beginAutomatic(expected: id, hopeOnly: false))
            await d.speakCaption(c.reply, expected: id, verified: { true })
            f.endpoint.callback?(.failure(reason))
            d.updateAutomatic(.waiting)
            if reason == .offline || reason == .provider(401, .payment) {
                try await f.rig.waitForAudio()
                f.rig.output.finish()
                #expect(d.usesDevice && d.continuous)
                if reason != .offline { #expect(try d.execute(.explain).contains("payment_issue")) }
                await d.speakCaption(c.reply, expected: id, verified: { true })
                f.rig.output.finish()
                #expect(d.stats.deviceStarts == 2 && d.stats.hits == 1)
            } else {
                #expect(d.mode == .off && d.reason == .network && f.rig.output.bytes == 0)
            }
            #expect(f.endpoint.requests.count == 1 && d.stats.requests == 1)
            #expect(try f.account.usage().unknown == 12)
        }
    }

    @Test func v14MissingKeyRequiresFreshSourceForFallback() async throws {
        let f = try LiveRig(keys: MissingAccess())
        defer { f.rig.clean() }
        let d = f.desk
        let id = d.workflowID
        let c = try await freshCaption("Sound check.")
        _ = try d.execute(.engine(.auto))
        d.renderer = { _, _ in Data(count: 2400) }
        try #require(d.beginReview() && d.beginAutomatic(expected: id, hopeOnly: false))
        let stale = await d.speakCaption(c.reply, expected: id, revalidate: { false }, verified: { true })
        #expect(!stale && !d.busy && !d.usesDevice)
        let accepted = await d.speakCaption(c.reply, expected: id, verified: { true })
        try await f.rig.waitForAudio()
        f.rig.output.finish()
        #expect(accepted && d.stats.deviceStarts == 1 && f.endpoint.requests.isEmpty)
        #expect(try f.account.usage().month == 0)
    }

    @Test func v14NoFallbackAfterAudioOrSkip() async throws {
        let c = try await freshCaption("Sound check.")
        for skip in [true, false] {
            let f = try LiveRig()
            defer { f.rig.clean() }
            let d = f.desk
            _ = try d.execute(.engine(.auto))
            d.renderer = { _, _ in Issue.record("Повтор после начала аудио"); return Data(count: 2400) }
            try #require(d.beginReview() && d.beginAutomatic(expected: d.workflowID, hopeOnly: false))
            await d.speakCaption(c.reply, expected: d.workflowID, verified: { true })
            if skip {
                _ = try d.execute(.skip)
            } else {
                let url = try #require(f.endpoint.requests.first?.url)
                f.endpoint.callback?(.response(url: url, status: 200, type: "audio/pcm", size: nil, reported: nil))
                f.endpoint.callback?(.bytes(Data(count: 2400)))
            }
            f.endpoint.callback?(.failure(.offline))
            d.updateAutomatic(.waiting)
            #expect(d.reason == .network && d.stats.deviceStarts == 0)
        }
    }

    @Test func v14DictionaryAccountingAndReplayOrder() async throws {
        let f = try LiveRig()
        defer { f.rig.clean() }
        let d = f.desk
        _ = try d.execute(.dictionary(["add", "Sound", "Проверка"]))
        let id = d.workflowID
        let first = try await freshCaption("Sound check.")
        let second = try await freshCaption("Проверка не пройдена.")
        try #require(d.beginReview() && d.beginAutomatic(expected: id, hopeOnly: false))
        for c in [first, second, first] {
            await d.speakCaption(c.reply, expected: id, verified: { true })
            if !d.speech.cacheHit { try f.endpoint.finish() }
            f.rig.output.finish()
        }
        let data = try #require(f.endpoint.requests.first?.httpBody)
        let payload = try #require(try JSONSerialization.jsonObject(with: data) as? [String: String])
        #expect(payload["text"] == "Проверка check." && payload["language_code"] == "en")
        #expect(try f.account.usage().month == 15 + second.reply.text.utf16.count)
        #expect(d.stats.saved == 15 && d.stats.startsByLanguage == ["ru": 1, "en": 2])
        for (n, language) in [(2, SpokenLanguage.russian), (3, .english), (1, .english)] {
            _ = try d.execute(.history(n, true))
            #expect(d.activeLanguage == language && d.speech.repeating)
            f.rig.output.finish()
        }
        #expect(d.stats.starts == 3 && f.endpoint.requests.count == 2 && d.speed == 100)
        _ = try d.execute(.clearCache)
        #expect(throws: SpeechError.denied) { try d.execute(.history(1, false)) }
    }

    @Test func v14PassiveComparisonNeverAdvancesActualGate() async throws {
        let c = try await freshCaption("Sound check.")
        let revision = try await freshCaption("Settings updated.")
        let queued = CaptionQueue()
        var result = GateComparison()
        queued.compare = { result.record(actual: $0, fast: $1, aggressive: $2) }
        #expect(queued.observe([c], at: .zero) == nil)
        #expect(queued.observe([c], at: .milliseconds(260)) == nil)
        let timing = FrameTiming(wait: .milliseconds(4), scan: .milliseconds(76), ocr: .milliseconds(60))
        #expect(queued.observe([revision], at: .milliseconds(320), timing: timing) == nil)
        #expect(queued.observe([revision], at: .milliseconds(820)) == nil)
        let item = try #require(queued.observe([revision], at: .milliseconds(940)))
        #expect(item.timing.ocr == .milliseconds(60) && item.since == .milliseconds(320))
        #expect(result.report.contains("620 мс") && result.report.contains("500 мс"))
        #expect(result.report.contains("риск раннего чтения 1"))
    }
}
