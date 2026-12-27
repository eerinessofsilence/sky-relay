import Harness
import Foundation
import ReplyRecognition
import Speech

package enum Mode: String, CaseIterable, Sendable {
    case off = "Выключено"
    case quiet = "Тихий"
    case harness = "Harness"
    case conversation = "Разговор"
    case sample = "Проба голоса"
}

package enum Interruption: String {
    case manual = "Пауза по команде"
    case permission = "Нет доступа к источнику"
    case wrongSource = "Нужно одно видимое окно подписанного Skydive"
    case stream = "Не удалось начать показ окна Skydive"
    case window = "Окно изменилось или закрылось"
    case display = "Изменилась конфигурация дисплеев"
    case audio = "Изменился аудиовыход. Проверьте устройство"
    case loop = "Возможна обратная связь"
    case sleep = "Mac перешёл в режим сна"
    case qa = "Идёт проверка QA"
    case elapsed = "Время сеанса истекло"
    case budget = "Достигнут лимит символов"
    case key = "Проверьте ключ ElevenLabs и разрешение на синтез"
    case rejected = "ElevenLabs отклонил запрос. Причина в skydive --explain"
    case provider = "Запрос отклонён. Проверьте Voice ID и тариф"
    case format = "Ответ не соответствует PCM 24 кГц"
    case network = "Передача прервана. Проверьте расход перед новой попыткой"
    case storage = "Счётчики недоступны"
    case library = "Набор сигналов недоступен"
    case sensitive = "Фильтр приватности отклонил строку"
    case recognition = "Не удалось выделить ответ"
    case playback = "Не удалось воспроизвести звук"
}

@MainActor package final class VoiceDesk {
    package private(set) var mode = Mode.off
    package private(set) var reason: Interruption?
    package private(set) var frames = 0
    private var qaOverride = false
    private var activeTickets = Set<String>()
    private var closedTickets = Set<String>()
    package var qaActive: Bool { qaOverride || !activeTickets.isEmpty }
    package private(set) var recognition: Status?
    package private(set) var timbre: Timbre
    package private(set) var model: Model
    package private(set) var volume: Int
    private(set) var speed: Int
    package var systemHealth: () -> String = { "Проверка устройств недоступна" }
    package var hotkeyToggle: ((Bool) -> Bool)?
    var hotkeysEnabled = false
    var codexEnabled = false
    var activeLanguage: SpokenLanguage?
    var pausedAt: ContinuousClock.Instant?
    var pausedTime = Duration.zero
    package var loginItem: ((Bool?) throws -> String)?
    package private(set) var suspended = false
    package private(set) var pauseVersion: UInt64 = 0
    package var requireHeadphones: Bool { defaults.bool(forKey: "headphonesOnly") }
    package var routeReady: () -> Bool = { true }
    package var routeChanged: (() -> Void)?
    package var newOnly = false
    package var latestOnly: Bool { defaults.bool(forKey: "latestOnly") }
    package var singlePending = false
    package var canInterrupt: Bool { !speech.awaitingResponse }
    package var onPause: (() -> Void)?
    var cache: CaptionAudioCache?
    private(set) var stats = SessionStats()
    private var cachedLatency: String?
    package var observeDevices: (Mode) -> Bool = { _ in true }
    package var stopObserving: () -> Void = {}
    package var reading: Bool { mode == .conversation && input != nil }
    package var canReplay: Bool { speech.canReplay || (!busy && !waitingForOutput && !suspended && cache?.recent(1) != nil) }
    package var engine: Engine { Engine(rawValue: defaults.string(forKey: "engine") ?? "") ?? .elevenlabs }
    package var startsLocally: Bool { engine == .local || (engine == .auto && live?.configured != true) }
    package var canStartSpeech: Bool { startsLocally || live?.configured == true }
    package var benchmark = GateComparison()
    package var captionTiming: CaptionTiming?
    var renderer: SpeechController.Renderer = { try await SystemVoice.render($0, language: $1) }
    private(set) var usesDevice = false
    private(set) var providerMessage: String?
    var panelSnapshot: (id: UInt64, requests: Int, time: ContinuousClock.Instant, usage: Usage?)?
    var engineLabel: String { usesDevice || engine == .local ? "macOS" : "ElevenLabs" }
    var dictionary: Pronunciation {
        get throws { try Pronunciation(defaults.dictionary(forKey: "pronunciation") as? [String: String] ?? [:]) }
    }
    package var busy: Bool { speech.busy }
    package var libraryReady: Bool { library != nil }
    package var continuous: Bool { automatic && session?.deadline == nil }
    package var secondsLeft: Int {
        guard let deadline = session?.deadline else { return 0 }
        return max(0, Int(ceil((deadline - now()) / .seconds(1))))
    }

    let defaults: UserDefaults
    private let ledger: Ledger?
    private let local: SpeechController
    var speech: SpeechController { online ?? local }
    private var online: SpeechController?
    package var live: LiveAccount?
    package private(set) var liveLabel: String?
    package var liveActive: Bool { liveLabel != nil }
    package var workflowID: UInt64 { generation }
    package var startCaptions: ((_ localOnly: Bool, _ once: Bool) throws -> Void)?
    package var permission: ((_ request: Bool) -> Bool)?
    package var quit: (() -> Void)?
    package var diagnostic: String?
    package var candidateStart: ContinuousClock.Instant?
    package var queuedTime = Duration.zero
    var latency: String? {
        if let cachedLatency { return cachedLatency }
        guard automatic, let candidateStart, let sentAt = speech.sentAt, let first = speech.firstPacket,
              let buffer = speech.firstBuffer else { return nil }
        let local = candidateStart.duration(to: sentAt)
        func ms(_ value: Duration) -> Int { Int(value / .milliseconds(1)) }
        return "Кадр → плеер \(ms(local + buffer)) мс (до запроса \(ms(local)), из них в очереди \(ms(queuedTime)), первые данные \(ms(first)), буфер \(ms(buffer - first)))"
    }
    package var onStop: (() -> Void)?
    package var limitWarning: Bool { liveActive && !speech.warnings.isEmpty }
    package private(set) var reviewing = false
    package var activeLabel: String { reviewing ? "Окно Skydive · локально" : liveLabel ?? mode.rawValue }

    package func beginReview() -> Bool {
        guard !qaActive, mode == .off, observeDevices(.conversation) else {
            singlePending = false
            return false
        }
        reviewing = true
        return true
    }

    let output: VoicePlayer?
    private let now: () -> Duration
    private let automated: Bool
    private var session: Session?
    private var lastSession = UUID()
    private var received = Set<String>()
    private var generation: UInt64 = 0
    private var input: (any Input)?
    private var task: Task<Void, Never>?
    private var library: PhraseLibrary?
    private var pendingSample: Int?
    private let zone = TimeZone.current
    private let monthly = 150_000
    var makeInput: (Session) throws -> any Input = { _ in throw SpeechError.denied }
    var makeLibrary: (Voice) throws -> PhraseLibrary = Signals.library
    var permitted: () -> Bool = { true }

    package convenience init(defaults: UserDefaults, player: VoicePlayer) {
        let clock: () -> Duration = { .seconds(ProcessInfo.processInfo.systemUptime) }
        let local = SpeechController.offline(player: player)
        self.init(ledger: nil, defaults: defaults, player: player, local: local, automated: false, now: clock)
    }

    init(ledger: Ledger?, defaults: UserDefaults, player: any Player, local: SpeechController,
         automated: Bool, now: @escaping () -> Duration) {
        self.ledger = ledger
        self.defaults = defaults
        self.now = now
        self.automated = automated
        self.local = local
        output = player as? VoicePlayer
        timbre = Timbre(rawValue: defaults.object(forKey: "timbre") as? Int ?? 1) ?? .medium
        model = Model(rawValue: defaults.string(forKey: "model") ?? "") ?? .flash
        volume = min(100, max(0, defaults.object(forKey: "volume") as? Int ?? 35))
        speed = min(200, max(50, defaults.object(forKey: "speedPercent") as? Int ?? 100))
        output?.volume = volume
        output?.speed = speed
    }

    func setSpeed(_ percent: Int) {
        speed = min(200, max(50, percent))
        defaults.set(speed, forKey: "speedPercent")
        clearOverrides("speedPercent")
        applySettings()
    }

    func suspendReading(_ value: Bool) throws {
        guard continuous else { throw SpeechError.denied }
        guard suspended != value else { return }
        suspended = value
        if value {
            pausedAt = .now
            pauseVersion &+= 1
            speech.suspendOutput()
            onPause?()
            stats.observation(reject: false, at: now())
        } else {
            if let pausedAt { pausedTime += pausedAt.duration(to: .now) }
            pausedAt = nil
            if !waitingForOutput { speech.resumeOutput() }
        }
    }

    package func recordObservation(rejected: Bool) {
        guard automatic, !suspended else { return }
        stats.observation(reject: rejected, at: now())
    }

    package func configure(timbre: Timbre, model: Model) {
        stop()
        self.timbre = timbre
        self.model = model
        defaults.set(timbre.rawValue, forKey: "timbre")
        defaults.set(model.rawValue, forKey: "model")
    }

    package func setVolume(_ percent: Int) {
        volume = min(100, max(0, percent))
        defaults.set(volume, forKey: "volume")
        clearOverrides("volume")
        applySettings()
    }

    package private(set) var automatic = false
    private var captionNumber = 0

    package func beginAutomatic(expected: UInt64, hopeOnly: Bool, once: Bool = false) -> Bool {
        guard expected == generation, reviewing, !qaActive, mode == .off,
              canStartSpeech, !hopeOnly || engine == .elevenlabs else { return false }
        let start = now()
        let ready = routeReady()
        if !ready && once { pause(.audio); return false }
        do { if ready { try output?.warmUp() } }
        catch { pause(.audio); return false }
        let current = Session(id: UUID(), generation: generation, start: start, deadline: (once || hopeOnly) ? start + .seconds(30) : nil)
        session = current
        usesDevice = startsLocally
        providerMessage = nil
        live?.lastSession = current.id
        if usesDevice {
            online = local
        } else if let account = live {
            online = SpeechController(transport: account.transport, keys: account.keys,
                                      ledger: account.ledger, player: account.player, now: now,
                                      settleInBackground: account.backgroundWrites)
        }
        benchmark = GateComparison()
        reviewing = false
        singlePending = false
        automatic = true
        stats = SessionStats()
        if continuous { cache = CaptionAudioCache() }
        self.hopeOnly = hopeOnly
        mode = .conversation
        liveLabel = hopeOnly ? "Проба Hope" : "Авто · Skydive"
        recognition = .waiting
        if !ready { routeChanged?() }
        return true
    }

    private var hopeOnly = false
    package private(set) var waitingForOutput = false

    package func outputChanged() {
        guard continuous else {
            if mode != .off || singlePending { pause(.audio) }
            return
        }
        guard !waitingForOutput else { return }
        waitingForOutput = true
        speech.suspendOutput()
        output?.coolDown()
    }

    package func reconnectOutput(expected: UInt64) -> Bool {
        guard generation == expected, continuous, waitingForOutput else { return true }
        do { try output?.warmUp() }
        catch { output?.coolDown(); return false }
        waitingForOutput = false
        if !suspended { speech.resumeOutput() }
        return true
    }

    package func waitForWindow() {
        guard continuous else { return }
        if speech.mode == .paused { return handle(speech.error) }
        recognition = .waiting
        if !busy { liveLabel = "Авто · Skydive" }
    }

    package func updateAutomatic(_ status: Status) {
        guard automatic, let session else { return }
        if !session.isActive(at: now()) { return pause(.elapsed) }
        if speech.mode == .paused { return handle(speech.error) }
        recognition = status
    }

    @discardableResult
    package func speakCaption(_ caption: ReviewedText, expected: UInt64,
                              replacing: Bool = false,
                              revalidate: @MainActor () async -> Bool = { true },
                              current: @MainActor () -> Bool = { true },
                              verified: @escaping @MainActor () -> Bool) async -> Bool {
        guard automatic, expected == generation, !qaActive, !waitingForOutput, !suspended, let session,
              let online,
              session.isActive(at: now()), verified(), online.mode != .paused else { return false }
        // activate останавливает старый плеер и делает его колбэки недействительными.
        guard routeReady(), !busy || (continuous && replacing && canInterrupt && current()) else { return false }
        let line = LiveLine.response(caption)
        guard !hopeOnly || (captionNumber == 0 && line.text == SpokenLanguage.english.example) else { return false }
        // Номер резерва уникален и после отказа до POST. Границу новой
        // реплики определяет очередь по кадрам, а не список строк за сеанс.
        guard !muted(line.language) else {
            diagnostic = "Звук выключен для " + line.language.name
            return false
        }
        activeLanguage = line.language
        applySettings()
        captionNumber += 1
        let version = pauseVersion
        let began = candidateStart
        let queue = queuedTime
        let timing = captionTiming
        pausedTime = .zero
        cachedLatency = nil
        do {
            let words = hopeOnly ? Pronunciation.empty : try dictionary
            let units = try words.apply(line.text).utf16.count
            let started: (Bool) -> Void = { [weak self] hit in
                guard let self, self.workflowID == expected else { return }
                let elapsed = began?.duration(to: .now)
                self.stats.started(elapsed: elapsed, queue: queue, cachedUnits: hit ? units : 0,
                                   first: self.online?.firstPacket, buffer: self.online?.firstBuffer,
                                   pause: self.pausedTime, language: line.language, device: self.usesDevice,
                                   timing: timing, dispatched: self.online?.sentAt)
                if hit || self.usesDevice, let elapsed {
                    let origin = hit ? "кэш" : "macOS"
                    self.cachedLatency = "Кадр → плеер \(Int(elapsed / .milliseconds(1))) мс (\(origin))"
                }
            }
            let device: () throws -> Void = { [weak self, weak online] in
                guard let self, let online, self.workflowID == expected, !self.qaActive,
                      !self.waitingForOutput, !self.suspended, self.pauseVersion == version,
                      self.routeReady(), !self.muted(line.language), verified() else { throw SpeechError.denied }
                self.usesDevice = true
                self.liveLabel = "macOS · " + line.language.rawValue
                try online.speakDevice(line, dictionary: words, cache: self.cache, render: self.renderer,
                    verified: { [weak self] in
                        guard let self else { return false }
                        return self.workflowID == expected && !self.qaActive && session.isActive(at: self.now()) &&
                            (self.permission?(false) ?? true)
                    }, started: started)
            }
            if usesDevice {
                guard current() else { return false }
                try device()
                return true
            }
            guard let account = live, let profile = account.profile else { throw SpeechError.key }
            let limits = Limits(reply: 500, session: hopeOnly ? 12 : 5000, day: 15000,
                                month: profile.monthly, zone: account.zone)
            liveLabel = "Авто · " + line.language.name
            try online.activate(Approval(session: session, purpose: .approved(profile, line,
                stillVerified: { [weak self] in
                    guard let self, self.generation == expected, self.automatic else { return false }
                    // Готовую отправку разрешено дочитать при потере процесса.
                    // До POST нужны и владелец, и разрешение, и актуальный кадр.
                    if self.continuous && (self.online?.sentAt != nil || self.online?.cacheHit == true) { return self.permission?(false) ?? true }
                    return verified()
                }), limits: limits, captionNumber: captionNumber))
            let fallback: (SpeechError) -> Void = { [weak self] error in
                guard let self, self.workflowID == expected, self.engine == .auto,
                      error.permitsDeviceFallback else { return }
                self.providerMessage = error.safeReason
                do { try device() }
                catch { self.handle(error as? SpeechError) }
            }
            try await online.speakApproved(cache: cache, dictionary: words, refusal: engine == .auto ? fallback : nil,
                                            started: started, revalidate: revalidate, current: { self.routeReady() && !self.muted(line.language) &&
                !self.waitingForOutput && !self.suspended && self.pauseVersion == version && current() })
            guard generation == expected else { return false }
            if online.sentAt != nil { stats.sent() }
            return online.sentAt != nil || online.cacheHit
        } catch {
            if generation == expected, usesDevice && online.busy { return true }
            if generation == expected { handle(error as? SpeechError) }
            return false
        }
    }

    /// Одна явная авторизация — ровно одна строка. Отказ не запускает имитацию.
    package func speakLive(_ line: LiveLine, expected: UInt64,
                           verified: @escaping @MainActor () -> Bool = { true }) async {
        guard expected == generation, !qaActive, mode == .off,
              let account = live, let profile = account.profile, verified() else { return }
        let target: Mode
        switch line {
        case .response: target = .conversation
        case .example, .notification: target = .sample
        }
        guard observeDevices(target) else { return pause(.audio) }
        let start = now()
        let session = Session(id: UUID(), generation: generation, start: start, deadline: start + .seconds(90))
        self.session = session
        account.lastSession = session.id
        let controller = SpeechController(transport: account.transport, keys: account.keys,
                                          ledger: account.ledger, player: account.player, now: now)
        online = controller
        mode = target
        liveLabel = "ElevenLabs · " + line.language.name
        let limits = Limits(reply: 500, session: 5000, day: 15000, month: profile.monthly, zone: account.zone)
        do {
            try controller.activate(Approval(session: session, purpose: .approved(profile, line,
                stillVerified: { [weak self] in
                    self?.generation == expected && self?.qaActive == false && verified()
                }), limits: limits))
            try await controller.speakApproved()
            guard generation == expected else { return }
            task = Task { [weak self] in
                while !Task.isCancelled, let self, self.generation == expected {
                    if controller.mode == .paused { self.handle(controller.error); return }
                    if !session.isActive(at: self.now()) { self.stop(); return }
                    try? await Task.sleep(for: .milliseconds(200))
                }
            }
        } catch {
            if generation == expected { handle(error as? SpeechError) }
        }
    }

    package func select(_ target: Mode) {
        stop()
        guard target != .off else { return }
        guard observeDevices(target) else { return pause(.audio) }
        do {
            let voice = try Voice(id: timbre.id, model: model)
            switch target {
            case .quiet, .harness:
                let sounds = try makeLibrary(voice)
                library = sounds
                speech.activateLocal(sounds)
            case .conversation, .sample:
                guard !qaActive else { return pause(.qa) }
                guard permitted() else { return pause(.permission) }
                let start = now()
                let session = Session(id: UUID(), generation: generation, start: start,
                                      deadline: start + .seconds(target == .sample ? 15 : 120))
                self.session = session
                lastSession = session.id
                guard usage != nil else { return pause(.storage) }
                let purpose: Approval.Purpose
                if target == .conversation {
                    input = try makeInput(session)
                    purpose = .conversation(voice, stillVerified: { [weak self] in
                        guard let self else { return false }
                        return self.session == session && self.input != nil && !self.qaActive && self.permitted()
                    })
                } else {
                    let pilot = try Pilot(id: session.id, candidates: Timbre.allCases.map(\.id), finalist: timbre.id)
                    purpose = .pilot(pilot)
                    pendingSample = model == .flash ? timbre.rawValue : 3
                }
                let limits = Limits(reply: 500, session: 5000, day: 15000, month: monthly, zone: zone)
                try speech.activate(Approval(session: session, purpose: purpose, limits: limits))
            case .off: return
            }
            mode = target
            if automated && session != nil { run(generation) }
        } catch {
            pause(target == .quiet || target == .harness ? .library : .permission)
        }
    }

    private func run(_ version: UInt64) {
        task = Task { [weak self] in
            while !Task.isCancelled, self?.generation == version {
                await self?.step()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func step() async {
        guard let session else { return }
        guard session.isActive(at: now()) else { return pause(.elapsed) }
        guard permitted() else { return pause(.permission) }
        guard speech.mode != .paused else { return handle(speech.error) }
        do {
            if let slot = pendingSample {
                pendingSample = nil
                try await speech.sample(slot)
            } else if mode == .sample {
                if !busy { stop() }
            } else if let input {
                let decision = try await input.read(at: now())
                guard self.session == session, !Task.isCancelled else { return }
                guard session.isActive(at: now()) else { return pause(.elapsed) }
                frames += 1
                recognition = decision.status
                switch decision.status {
                case .stopped: return pause(.window)
                case .unsafeRegion, .unavailable, .uncertain: return pause(.recognition)
                default: break
                }
                if let reply = decision.reply { try await speech.speak(reply) }
            }
        } catch {
            if self.session == session { handle(error as? SpeechError) }
        }
    }

    private func handle(_ error: SpeechError?) {
        if let message = error?.safeReason { providerMessage = message }
        switch error {
        case .sensitive: pause(.sensitive)
        case .provider: pause(.rejected)
        case .limit, .length: pause(.budget)
        case .storage: pause(.storage)
        case .http(401), .http(403), .key: pause(.key)
        case .http: pause(.provider)
        case .format: pause(.format)
        case .offline, .timeout, .interrupted: pause(.network)
        case .expired: pause(.elapsed)
        case .denied: pause(.permission)
        default: pause(.playback)
        }
    }

    package func setQA(_ active: Bool) {
        qaOverride = active
        if active && (session != nil || reviewing || onStop != nil) { pause(.qa) }
    }

    package func pause(_ reason: Interruption) {
        reset()
        self.reason = reason
    }

    package func stop() {
        reset()
        reason = nil
    }

    private func reset() {
        codexEnabled = false
        activeLanguage = nil
        applySettings()
        pausedAt = nil
        pausedTime = .zero
        singlePending = false
        newOnly = false
        cache = nil
        cachedLatency = nil
        suspended = false
        onPause = nil
        waitingForOutput = false
        usesDevice = false
        captionTiming = nil
        candidateStart = nil
        queuedTime = .zero
        diagnostic = nil
        generation &+= 1
        session = nil
        mode = .off
        speech.stop()
        if automatic { output?.coolDown() }
        reviewing = false
        automatic = false
        captionNumber = 0
        online = nil
        liveLabel = nil
        let cancel = onStop
        onStop = nil
        cancel?()
        stopObserving()
        task?.cancel()
        task = nil
        input = nil
        library = nil
        pendingSample = nil
        recognition = nil
        frames = 0
    }

    package func replay() {
        guard canReplay, routeReady() else { return }
        do { try repeatAudio(1, slow: false) } catch { handle(error as? SpeechError) }
    }

    func repeatAudio(_ number: Int, slow: Bool) throws {
        guard canReplay, routeReady(), !suspended, !waitingForOutput else { throw SpeechError.denied }
        if let (clip, language) = cache?.recent(number) {
            guard !muted(language) else { throw SpeechError.denied }
            activeLanguage = language
            applySettings()
            if slow { output?.speed = max(50, setting("speedPercent", language) * 3 / 4) }
            do { try speech.replayClip(clip) { [weak self] in self?.applySettings() } }
            catch { applySettings(); throw error }
        } else {
            guard number == 1, !slow else { throw SpeechError.denied }
            try speech.replay()
        }
    }

    package func accept(_ notice: VerifiedNotice) throws {
        try remember(notice.eventID)
        if let key = notice.ticketKey {
            if notice.event == .started {
                guard !closedTickets.contains(key) else { throw SpeechError.duplicate }
                activeTickets.insert(key)
                if session != nil || reviewing || onStop != nil { pause(.qa) }
            } else {
                guard closedTickets.insert(key).inserted else { throw SpeechError.duplicate }
                activeTickets.remove(key)
            }
        }
        try playSignal(notice.event)
    }

    /// Только координатор после подтверждённого закрытия без голосового итога.
    package func reconcileClosedQA(run: String, ticket: String) throws {
        let key = try VerifiedNotice.ticket(run: run, id: ticket)
        guard activeTickets.remove(key) != nil else { throw SpeechError.denied }
        closedTickets.insert(key)
    }

    func turnEnded(_ digest: Data) throws {
        guard digest.count == 32, codexEnabled, mode == .quiet, !qaActive, routeReady() else {
            throw SpeechError.denied
        }
        try remember("turn-" + digest.base64EncodedString())
        try speech.turnSignal()
    }

    func manualSignal(_ event: Phrase, id: String) throws {
        guard [.blocked, .user, .uat].contains(event) else { throw SpeechError.denied }
        try remember("manual-" + id)
        try playSignal(event)
    }

    private func remember(_ id: String) throws {
        guard received.count < 4096, received.insert(id).inserted else { throw SpeechError.duplicate }
    }

    func deliver(_ event: Phrase, id: String) throws {
        try remember(id)
        if event == .started { setQA(true) }
        if [.passed, .failed, .blocked, .timeout, .focus].contains(event) { setQA(false) }
        try playSignal(event)
    }

    private func playSignal(_ event: Phrase) throws {
        guard mode == .harness || (mode == .quiet && [.blocked, .user, .uat].contains(event))
        else { throw SpeechError.denied }
        do { try speech.notify(event, id: UUID()) }
        catch let error as SpeechError {
            if error != .duplicate && error != .denied { handle(error) }
            throw error
        }
    }

    package func checkContinuity() {
        guard !qaActive else { return }
        select(.quiet)
        guard mode == .quiet else { return }
        do { try speech.checkContinuity() }
        catch { handle(error as? SpeechError) }
    }

    package func testSound() throws {
        guard mode == .quiet || mode == .harness else { throw SpeechError.denied }
        try playSignal(.user)
    }

    private var usage: Usage? { try? ledger?.usage(session: lastSession, now: Date(), zone: zone) }
    package var totals: [String] {
        guard let usage else { return [Interruption.storage.rawValue] }
        return ["Сеанс · \(usage.session) из 5 000", "Сегодня · \(usage.day) из 15 000",
                "Месяц · \(usage.month) из 150 000", "Осталось за месяц · \(max(0, monthly - usage.month))",
                "Неопределённый расход · \(usage.unknown)"]
    }
}
