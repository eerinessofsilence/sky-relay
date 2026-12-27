import Foundation
import ReplyRecognition

/// Все переходы, запуск POST и постановка буфера сериализованы.
/// Идентификатор операции меняется до отмены транспорта и очистки плеера.
@MainActor package final class SpeechController {
    package enum Mode { case off, paused, online, local }
    package private(set) var mode = Mode.off
    package private(set) var error: SpeechError?
    package private(set) var warnings = Set<Scope>()
    package var busy: Bool { token != nil }
    package var canReplay: Bool { !outputSuspended && !busy && replayData != nil }
    private var replayFinished: (() -> Void)?
    private var refusal: ((SpeechError) -> Void)?
    private var checkDevice: (() -> Bool)?
    package private(set) var deviceSpeech = false
    package private(set) var repeating = false
    private var requestStart: Duration?
    package private(set) var sentAt: ContinuousClock.Instant?
    package private(set) var firstPacket: Duration?
    package private(set) var firstBuffer: Duration?

    private let transport: any Transport
    private let keys: any KeySource
    private let ledger: any Accounting
    private let settleInBackground: Bool
    private let player: any Player
    private let now: () -> Duration
    private let date: () -> Date
    private var approval: Approval?
    private var library: PhraseLibrary?
    private var events = Set<UUID>()
    private var credentialsBlocked = false
    private var latestSequence: UInt64?
    private var token: UUID?
    private var generation = UUID()
    private var pending: Order?
    private var currentID: String?
    private var cancel: (() -> Void)?
    private var monitor: Task<Void, Never>?
    private var deadline: Duration?
    private var pcm = PCM()
    private var reported: Int?
    private var playbackDeadline: Duration?
    private var skipping = false
    private var retainAudio = true
    private var settlementPending = false
    package var awaitingResponse: Bool { busy && (!ended || settlementPending) }
    private var buffers = 0
    private var scheduledBytes = 0
    private var outputVersion: UInt64 = 0
    private var outputSuspended = false
    private var ended = false
    private var replayData: Data?
    private var completedAudio: ((Data) -> Void)?
    private var firstAudio: ((Bool) -> Void)?
    package private(set) var cacheHit = false

    package init(transport: any Transport, keys: any KeySource, ledger: any Accounting,
                 player: any Player, now: @escaping () -> Duration,
                 date: @escaping () -> Date = Date.init, settleInBackground: Bool = false) {
        self.transport = transport
        self.keys = keys
        self.ledger = ledger
        self.player = player
        self.now = now
        self.date = date
        self.settleInBackground = settleInBackground
    }

    package func activate(_ approval: Approval) throws {
        stop()
        guard !credentialsBlocked else { throw SpeechError.key }
        try validate(approval)
        self.approval = approval
        mode = .online
        watch()
    }

    package func activateLocal(_ library: PhraseLibrary) {
        stop()
        self.library = library
        mode = .local
    }

    package func pause() { stop(); mode = .paused }

    // Смена устройства не отменяет запрос. Завершаем приём PCM в памяти.
    package func suspendOutput() {
        guard !outputSuspended else { return }
        outputSuspended = true
        outputVersion &+= 1
        playbackDeadline = nil
        // Потребление промежуточного блока не доказывает, что устройство его вывело.
        let margin = (player as? any BufferedPlayer)?.recoveryBytes ?? 0
        pcm.rewindScheduled(scheduledBytes + margin)
        scheduledBytes = 0
        buffers = 0
        player.stop()
    }

    package func resumeOutput() {
        guard outputSuspended else { return }
        outputSuspended = false
        guard let token else { return }
        do { try pump(token) }
        catch { fail(error as? SpeechError ?? .player) }
    }

    package func forgetReplay() {
        replayData = nil
        if busy { retainAudio = false; completedAudio = nil }
    }

    /// Пропускаем звук, уже начатый POST принимаем до подтверждения расхода.
    package func skip() {
        guard busy else { return }
        if deviceSpeech { clearOperation(); return }
        skipping = true
        outputVersion &+= 1
        completedAudio = nil
        firstAudio = nil
        replayData = nil
        playbackDeadline = nil
        player.stop()
        scheduledBytes = 0
        buffers = 0
        if ended && !settlementPending { clearOperation() }
    }

    package func stop() {
        outputSuspended = false
        cacheHit = false
        deviceSpeech = false
        checkDevice = nil
        requestStart = nil
        sentAt = nil
        firstPacket = nil
        firstBuffer = nil
        generation = UUID()
        mode = .off
        latestSequence = nil
        approval = nil
        library = nil
        replayData = nil
        pending = nil
        monitor?.cancel()
        monitor = nil
        clearOperation()
    }

    private func clearOperation() {
        token = nil
        repeating = false
        replayFinished?()
        replayFinished = nil
        refusal = nil
        skipping = false
        retainAudio = true
        settlementPending = false
        playbackDeadline = nil
        completedAudio = nil
        firstAudio = nil
        player.stop()
        cancel?()
        cancel = nil
        deadline = nil
        currentID = nil
        pcm = PCM()
        buffers = 0
        scheduledBytes = 0
        reported = nil
        ended = false
    }

    private func fail(_ reason: SpeechError) {
        switch reason {
        case .key, .http(401), .http(403), .provider(401, _), .provider(403, _): credentialsBlocked = true
        default: break
        }
        let fallback = firstPacket == nil && firstBuffer == nil && !skipping ? refusal : nil
        pause()
        error = reason
        fallback?(reason)
    }

    private func validate(_ approval: Approval) throws {
        let time = now()
        guard approval.session.isActive(at: time) else { throw SpeechError.expired }
        switch approval.purpose {
        case .conversation(_, let verified), .approved(_, _, let verified):
            guard verified() else { throw SpeechError.denied }
        case .pilot: break
        }
    }

    private func watch() {
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, let self else { return }
                self.tick()
            }
        }
    }

    func tick() {
        guard approval != nil || checkDevice != nil else { return }
        do {
            if let approval { try validate(approval) }
            if checkDevice?() == false { throw SpeechError.denied }
            if let deadline, now() >= deadline { throw SpeechError.timeout }
            if let playbackDeadline, !outputSuspended, now() >= playbackDeadline {
                throw SpeechError.player
            }
        } catch { fail(error as? SpeechError ?? .denied) }
    }

    package func speak(_ reply: VerifiedReply) async throws {
        guard let approval else { throw SpeechError.denied }
        let order = try Order(reply: reply, approval: approval)
        try check(order, approval)
        if let latestSequence, reply.sequence <= latestSequence { throw SpeechError.duplicate }
        latestSequence = reply.sequence
        if busy {
            pending = order
            return
        }
        try await send(order, approval)
    }

    /// Каждая проба требует отдельного вызова. Очередь и переход к другой модели исключены.
    package func speakApproved(cache: CaptionAudioCache? = nil, dictionary: Pronunciation = .empty,
                               refusal: ((SpeechError) -> Void)? = nil, started: ((Bool) -> Void)? = nil,
                               revalidate: @MainActor () async -> Bool = { true },
                               current: @MainActor () -> Bool = { true }) async throws {
        guard let approval, !busy else { throw SpeechError.denied }
        let order = try Order(approved: approval, now: now(), dictionary: dictionary)
        self.refusal = refusal
        firstAudio = started
        if let cache, approval.captionNumber != nil, approval.session.deadline == nil {
            try check(order, approval)
            let key = CaptionAudioCache.Key(text: order.text, voice: order.voice, language: order.language)
            completedAudio = { [weak cache] in cache?.store($0, for: key) }
            if let pcm = cache.lookup(key) {
                guard current() else { firstAudio = nil; completedAudio = nil; return }
                cacheHit = true
                try play(pcm)
                return
            }
        }
        try await send(order, approval, revalidate: revalidate, current: current)
    }

    package func sample(_ slot: Int) async throws {
        guard let approval, !busy else { throw SpeechError.denied }
        try await send(Order(slot: slot, approval: approval, now: now()), approval)
    }

    private func check(_ order: Order, _ approval: Approval) throws {
        try validate(approval)
        guard mode == .online, !credentialsBlocked else { throw SpeechError.denied }
        let age = now() - order.created
        guard age >= .zero, age <= .seconds(5) else { throw SpeechError.expired }
        guard !order.text.isEmpty, order.text.utf16.count <= approval.limits.reply else { throw SpeechError.length }
    }

    private func send(_ order: Order, _ approval: Approval,
                      revalidate: @MainActor () async -> Bool = { true }, current: @MainActor () -> Bool = { true }) async throws {
        try check(order, approval)
        let op = UUID()
        token = op
        currentID = order.id
        error = nil
        warnings = []
        let id = order.id, session = approval.session.id, limits = approval.limits
        let payload = Payload(text: order.text, model_id: order.voice.model.rawValue, language_code: order.language)
        var reserved = false
        do {
            let key = try await Task.detached { [keys] in
                do { return try keys.read() } catch { throw SpeechError.key }
            }.value
            guard op == token, !Task.isCancelled else { throw SpeechError.interrupted }
            try check(order, approval)
            let request = try ElevenLabs.request(voice: order.voice, payload: payload, key: key)
            let instant = date()
            let crossed = try await Task.detached { [ledger] in
                try ledger.reserve(id: id, session: session, count: payload.units, limits: limits, now: instant)
            }.value
            reserved = true
            let sourceOK = op == token && !Task.isCancelled && !skipping
            let allowed = sourceOK ? await revalidate() : false
            guard op == token, !Task.isCancelled else { throw SpeechError.interrupted }
            guard allowed, !skipping, current() else {
                reserved = false
                try await settleUnsent(id)
                if op == token {
                    clearOperation()
                    self.approval = nil
                    monitor?.cancel()
                    monitor = nil
                }
                return
            }
            try check(order, approval)
            warnings = crossed
            deadline = now() + .seconds(10)
            let url = try ElevenLabs.endpoint(order.voice)
            requestStart = now()
            sentAt = .now
            cancel = try transport.start(request, voice: order.voice) { [weak self] event in
                self?.receive(event, url: url, op: op)
            }
            replayData = nil
        } catch {
            var reason = error as? SpeechError ?? .storage
            if reserved {
                do { try await settleUnsent(id) }
                catch { reason = .storage }
            }
            // Получение ключа могло задержаться. Ещё не отправленную устаревшую
            // плашку нельзя озвучивать и через запасной движок.
            if reason == .key, refusal != nil, op == token, !Task.isCancelled {
                let valid = await revalidate()
                guard op == token, !Task.isCancelled else { throw SpeechError.interrupted }
                if !valid || !current() {
                    clearOperation()
                    return
                }
            }
            if op == token {
                if reason == .duplicate { clearOperation() }
                else { fail(reason) }
            }
            throw reason
        }
    }

    private func settleUnsent(_ id: String) async throws {
        try await Task.detached { [ledger] in
            try ledger.settle(id: id, outcome: .unsent, reported: nil)
        }.value
    }

    private func receive(_ event: StreamEvent, url: URL, op: UUID) {
        guard op == token, !ended, let id = currentID else { return }
        tick()
        guard op == token else { return }
        do {
            switch event {
            case let .response(actual, status, type, size, cost):
                guard actual == url else { throw SpeechError.address }
                guard status == 200 else { throw SpeechError.http(status) }
                try pcm.accept(type, size: size)
                if let cost, cost >= 0 { reported = cost }
            case .bytes(let data):
                guard !data.isEmpty else { return }
                try pcm.append(data)
                if let requestStart {
                    let elapsed = now() - requestStart
                    if firstPacket == nil { firstPacket = elapsed }
                    if approval?.captionNumber != nil, let firstPacket {
                        pcm.observeArrival(elapsed: elapsed - firstPacket)
                    }
                }
                deadline = now() + .seconds(5)
            case .end:
                try pcm.validateEnd()
                deadline = nil
                ended = true
                cancel = nil
                if settleInBackground {
                    settlementPending = true
                    // Создаём работу до выхода из callback. Стоп не отменяет учёт принятого потока.
                    let write = Task.detached { [ledger, reported] in
                        try ledger.settle(id: id, outcome: .completed, reported: reported)
                    }
                    Task { [weak self] in
                        let result = await write.result
                        guard let self, self.token == op else { return }
                        self.settlementPending = false
                        guard case .success = result else { self.fail(.storage); return }
                        do { try self.pump(op) } catch { self.fail(.player) }
                    }
                } else {
                    try ledger.settle(id: id, outcome: .completed, reported: reported)
                }
            case .failure(let reason): throw reason
            }
            try pump(op)
        } catch { fail(error as? SpeechError ?? .interrupted) }
    }

    // Не более трёх запланированных блоков. Стоп всегда очищает очередь узла.
    private func pump(_ op: UUID) throws {
        if skipping {
            if ended && !settlementPending { clearOperation() }
            return
        }
        guard !outputSuspended else { return }
        let version = outputVersion
        let device = player as? any BufferedPlayer
        if device != nil, !ended, let approval, case .approved(_, .example, _) = approval.purpose {
            return // Короткие голосовые пробы загружаем полностью до начала звучания.
        }
        while buffers < 3, let block = try pcm.next(final: ended, device: device != nil) {
            if let approval { try validate(approval) }
            if checkDevice?() == false { throw SpeechError.denied }
            buffers += 1
            let size = block.count
            scheduledBytes += size
            do {
                let done: @MainActor @Sendable () -> Void = { [weak self] in
                    guard let self, self.token == op, self.outputVersion == version else { return }
                    self.buffers -= 1
                    self.scheduledBytes -= size
                    self.playbackDeadline = self.buffers == 0 ? nil : self.now() + .seconds(4)
                    do { try self.pump(op) }
                    catch { self.fail(error as? SpeechError ?? .player) }
                }
                if let device { try device.enqueue(block, final: ended && pcm.empty, played: done) }
                else { try player.schedule(block, played: done) }
                playbackDeadline = now() + .seconds(4)
                if firstBuffer == nil, let requestStart { firstBuffer = now() - requestStart }
                if let started = firstAudio {
                    firstAudio = nil
                    started(cacheHit)
                }
            } catch { throw SpeechError.player }
        }
        guard ended, buffers == 0, !settlementPending else { return }
        completedAudio?(pcm.data)
        replayData = retainAudio ? pcm.data : nil
        clearOperation()
        if let next = pending, let approval {
            pending = nil
            let generation = self.generation
            Task { [weak self] in
                guard let self, !self.busy, self.generation == generation else { return }
                do { try await self.send(next, approval) }
                catch {
                    if self.generation == generation { self.error = error as? SpeechError ?? .interrupted }
                }
            }
        }
    }

    package func notify(_ event: Phrase, id: UUID) throws {
        guard mode == .local, let library else { throw SpeechError.denied }
        guard events.insert(id).inserted else { throw SpeechError.duplicate }
        guard !busy else { throw SpeechError.denied }
        try play(library.clip(event))
    }

    /// Только локальный сигнал постоянной амплитуды с плавными краями.
    package func turnSignal() throws {
        guard mode == .local, !busy else { throw SpeechError.denied }
        let samples: [Int16] = (0..<4800).map { n in
            let t = Double(n) / 24000
            let envelope = min(1, Double(min(n, 4799 - n)) / 300)
            return Int16(4200 * envelope * sin(2 * .pi * 660 * t)).littleEndian
        }
        try play(samples.withUnsafeBytes { Data($0) })
    }

    package func checkContinuity() throws {
        guard mode == .local, !busy else { throw SpeechError.denied }
        let samples: [Int16] = (0..<48000).map { n in
            let t = Double(n) / 24000
            let level = min(1, Double(min(n, 47999 - n)) / 1200)
            return Int16(4000 * level * sin(2 * .pi * (300 * t + 60 * t * t))).littleEndian
        }
        try play(samples.withUnsafeBytes { Data($0) })
    }

    package typealias Renderer = @MainActor @Sendable (String, SpokenLanguage) async throws -> Data

    package func speakDevice(_ line: LiveLine, dictionary: Pronunciation, cache: CaptionAudioCache?,
                             render: @escaping Renderer, verified: @escaping () -> Bool,
                             started: @escaping (Bool) -> Void) throws {
        guard verified() else { throw SpeechError.denied }
        let text = try dictionary.apply(line.text)
        guard text.utf16.count <= 500 else { throw SpeechError.length }
        stop()
        error = nil
        warnings = []
        mode = .local
        deviceSpeech = true
        checkDevice = verified
        firstAudio = started
        watch()
        let key = CaptionAudioCache.Key(text: text, voice: nil, language: line.language.rawValue)
        if let cache {
            completedAudio = { [weak cache] in cache?.store($0, for: key) }
            if let hit = cache.lookup(key) {
                cacheHit = true
                try play(hit)
                return
            }
        }
        let op = UUID()
        token = op
        let task = Task { [weak self] in
            do {
                let data = try await render(text, line.language)
                guard let self, self.token == op, !Task.isCancelled else { return }
                guard verified() else { throw SpeechError.denied }
                try self.play(data)
            } catch {
                if self?.token == op { self?.fail(error as? SpeechError ?? .player) }
            }
        }
        cancel = { task.cancel() }
    }

    package func replayClip(_ data: Data, finished: @escaping () -> Void) throws {
        guard !outputSuspended, !busy, mode == .online || deviceSpeech else { throw SpeechError.denied }
        if let approval { try validate(approval) }
        repeating = true
        replayFinished = finished
        retainAudio = false
        try play(data)
    }

    package func replay() throws {
        guard !outputSuspended, !busy, let replayData, mode == .online || mode == .local else { throw SpeechError.denied }
        if let approval { try validate(approval) }
        repeating = true
        try play(replayData)
    }

    private func play(_ data: Data) throws {
        let op = UUID()
        token = op
        ended = true
        do {
            try pcm.accept("audio/pcm", size: data.count)
            try pcm.append(data)
            try pump(op)
        } catch {
            let reason = error as? SpeechError ?? .player
            fail(reason)
            throw reason
        }
    }
}
