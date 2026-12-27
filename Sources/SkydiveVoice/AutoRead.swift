import AppKit
import ReplyRecognition
import Speech
import VoiceControl

@MainActor enum AutoRead {
    // Даже единственное служебное окно не является источником ответов.
    static func choose(_ overlays: [Bool]) -> Int? {
        let candidates = overlays.indices.filter { overlays[$0] }
        return candidates.count == 1 ? candidates.first : nil
    }

    static func start(_ desk: VoiceDesk, localOnly: Bool, once: Bool, newOnly: Bool = false) throws {
        guard !desk.qaActive, !desk.reviewing, desk.mode == .off,
              localOnly || desk.canStartSpeech else { throw SpeechError.denied }
        desk.stop()
        desk.singlePending = once
        desk.newOnly = newOnly
        guard desk.beginReview() else { throw SpeechError.player }
        let id = desk.workflowID
        let work = Task {
            do {
                try await follow(desk, localOnly: localOnly, once: once, id: id) { queue in
                    let version = desk.pauseVersion
                    let windows = try await SkydiveWindow.list()
                    guard version == desk.pauseVersion else { throw CaptureProblem.changed }
                    guard id == desk.workflowID, !Task.isCancelled else { return }
                    guard windows.contains(where: \.fullOverlay) else { throw CaptureProblem.missing }
                    guard let index = choose(windows.map(\.fullOverlay)) else { throw CaptureProblem.source }
                    let window = windows[index]
                    let reader = try await OverlayReader(window: window) {
                        version == desk.pauseVersion && id == desk.workflowID && !desk.suspended
                    }
                    let cancel = desk.onStop
                    defer {
                        reader.close()
                        if id == desk.workflowID {
                            desk.onStop = cancel
                            desk.onPause = nil
                        }
                    }
                    guard id == desk.workflowID, !Task.isCancelled else { return }
                    guard version == desk.pauseVersion else { throw CaptureProblem.changed }
                    desk.onPause = { [weak reader] in reader?.close() }
                    desk.onStop = { [weak reader] in reader?.close(); cancel?() }
                    desk.diagnostic = nil
                    try await watch(desk, localOnly: localOnly, once: once, id: id, queue: queue, verified: {
                        window.stillRunning && CGPreflightScreenCaptureAccess()
                    }, checkWindow: { if once { _ = try await window.resolve() } },
                       select: { reader.selected = $0 },
                       validate: { try await reader.validate(once: once) }, revalidate: {
                           do { return try await reader.validate(once: once, force: true) }
                           catch { reader.close(); return false }
                       }, current: { reader.isCurrent },
                       arrival: { reader.newFrameAt }, timing: { reader.timing }, rejected: { reader.rejected }, read: { try await reader.read(once: once) })
                }
            } catch {
                guard desk.workflowID == id else { return }
                switch error {
                case CaptureProblem.source: desk.pause(.wrongSource)
                case CaptureProblem.permission: desk.pause(.permission)
                case CaptureProblem.changed: desk.pause(.window)
                default: desk.pause(.stream)
                }
            }
        }
        guard localOnly || once else {
            desk.onStop = { work.cancel() }
            return
        }
        let timer = Task {
            try await Task.sleep(for: .seconds(30))
            guard desk.workflowID == id else { return }
            let detail = desk.diagnostic
            desk.pause(.elapsed)
            desk.diagnostic = detail
        }
        desk.onStop = { work.cancel(); timer.cancel() }
    }

    // Привязка к окну живёт меньше сеанса и его счётчика расходов.
    // Начатый запрос не повторяем. Новая привязка проходит все проверки заново.
    static func follow(_ desk: VoiceDesk, localOnly: Bool, once: Bool, id: UInt64,
                       attach: @MainActor (CaptionQueue) async throws -> Void) async throws {
        let continuous = !localOnly && !once
        if continuous {
            if !desk.startsLocally {
                let usage = await desk.live?.snapshot()
                guard id == desk.workflowID, !Task.isCancelled else { return }
                guard let usage else { desk.pause(.storage); return }
                if usage.lastUnsettled { desk.newOnly = true }
            }
            guard desk.beginAutomatic(expected: id, hopeOnly: false) else { throw CaptureProblem.changed }
        }
        let queue = CaptionQueue(newOnly: desk.newOnly, latestOnly: desk.latestOnly)
        var absentSince: ContinuousClock.Instant?
        while id == desk.workflowID && !Task.isCancelled {
            if desk.suspended {
                absentSince = nil
                try await Task.sleep(for: .milliseconds(80))
                continue
            }
            do {
                try await attach(queue)
                return
            } catch let issue as CaptureProblem {
                guard id == desk.workflowID, !Task.isCancelled else { return }
                switch issue {
                case .missing:
                    queue.emptyBaseline()
                    let since = absentSince ?? .now
                    absentSince = since
                    if since.duration(to: .now) >= .milliseconds(200), !desk.busy { queue.forgetDelivered() }
                case .source where continuous, .stream where continuous, .changed where continuous:
                    absentSince = nil
                default: throw issue
                }
                queue.detach()
                if continuous {
                    desk.recordObservation(rejected: false)
                    desk.waitForWindow()
                }
                if desk.suspended { desk.diagnostic = nil; continue }
                guard id == desk.workflowID else { return }
                switch issue {
                case .source: desk.diagnostic = "Жду одно подтверждённое окно Skydive"
                case .stream: desk.diagnostic = "Переподключаю поток окна Skydive"
                default: desk.diagnostic = "Жду окно ответа Skydive"
                }
                try await Task.sleep(for: .milliseconds(issue == .stream ? 1000 : issue == .source ? 400 : 150))
            }
        }
    }

    static func watch(_ desk: VoiceDesk, localOnly: Bool, once: Bool = false, id: UInt64,
                      queue: CaptionQueue = CaptionQueue(),
                      verified: @escaping @MainActor () -> Bool,
                      checkWindow: @MainActor () async throws -> Void = {},
                      select: @MainActor (Caption) -> Void = { _ in },
                      validate: @MainActor () async throws -> Bool = { true },
                      revalidate: @MainActor () async -> Bool = { true },
                      current: @MainActor () -> Bool = { true },
                      arrival: @MainActor () -> ContinuousClock.Instant? = { nil },
                      timing: @MainActor () -> FrameTiming = { FrameTiming() },
                      rejected: @MainActor () -> [CGRect] = { [] },
                      read: @MainActor () async throws -> [Caption]) async throws {
        if !localOnly && !desk.automatic {
            guard desk.beginAutomatic(expected: id, hopeOnly: false, once: once) else { throw CaptureProblem.changed }
        }
        if !localOnly {
            queue.compare = { [weak desk] actual, fast, aggressive in
                desk?.benchmark.record(actual: actual, fast: fast, aggressive: aggressive)
            }
        }
        let start = ContinuousClock.now
        let version = desk.pauseVersion
        var frames = 0
        var sent: String?
        while id == desk.workflowID && !Task.isCancelled {
            guard !desk.suspended, version == desk.pauseVersion, verified() else { throw CaptureProblem.changed }
            if !localOnly {
                desk.updateAutomatic(desk.recognition ?? .waiting)
                guard id == desk.workflowID else { return }
            }
            if once, let sent, !desk.busy {
                guard desk.canReplay else { throw CaptureProblem.changed }
                desk.stop()
                desk.diagnostic = "Воспроизведено · " + sent
                return
            }
            if desk.busy {
                try await checkWindow()
                guard id == desk.workflowID, !Task.isCancelled else { return }
                if once {
                    try await Task.sleep(for: .milliseconds(200))
                    continue
                }
            }
            var idle = false
            let frameStart = ContinuousClock.now
            do {
                let captions = try await read()
                guard id == desk.workflowID, verified(), !Task.isCancelled else { throw CaptureProblem.changed }
                guard version == desk.pauseVersion else { throw CaptureProblem.changed }
                idle = captions.isEmpty && !desk.busy
                let skipped = rejected()
                desk.recordObservation(rejected: !skipped.isEmpty)
                frames += 1
                desk.diagnostic = skipped.isEmpty ? nil : "Пропущено областей · \(skipped.count)"
                // Время стабильности включает ожидание кадра, пока Vision
                // заканчивал предыдущий. Повторное чтение берёт живые часы.
                let observed = start.duration(to: arrival() ?? frameStart)
                if !desk.busy { queue.playbackFinished() }
                queue.latestOnly = desk.latestOnly
                let item = queue.observe(captions, at: observed, rejected: skipped, timing: timing())
                let replacing = desk.continuous && desk.busy && desk.canInterrupt && (queue.canReplacePlayback || queue.latestOnly)
                if let item, !desk.busy || replacing, !desk.waitingForOutput {
                    let checksFrom = ContinuousClock.now
                    select(item.caption)
                    guard try await validate() else { throw Status.stale }
                    guard id == desk.workflowID, verified(), !Task.isCancelled else { throw CaptureProblem.changed }
                    guard version == desk.pauseVersion else { throw CaptureProblem.changed }
                    guard !desk.busy || replacing else { continue }
                    let line = LiveLine.response(item.caption.reply)
                    let summary = "ответ · \(line.language.name) · \(line.units) симв."
                    if localOnly {
                        desk.stop()
                        desk.diagnostic = "Плашка подтверждена · \(summary) · блоков \(captions.count) · кадров \(frames) · без отправки"
                        return
                    }
                    if desk.muted(line.language) {
                        desk.diagnostic = "Пропуск · нет громкости для " + line.language.name
                        if once { desk.stop(); desk.diagnostic = "Нулевая громкость"; return }
                        queue.ignore(item)
                        continue
                    }
                    desk.updateAutomatic(.accepted)
                    guard id == desk.workflowID else { return }
                    desk.candidateStart = start.advanced(by: item.since)
                    desk.queuedTime = observed - item.readyAt
                    desk.captionTiming = CaptionTiming(frame: item.timing, stability: item.readyAt - item.since,
                                                       checksFrom: checksFrom)
                    if await desk.speakCaption(item.caption.reply, expected: id, replacing: replacing,
                                               revalidate: revalidate, current: current, verified: verified) {
                        queue.delivered(item)
                        sent = summary
                    }
                } else if captions.isEmpty {
                    desk.diagnostic = "Жду ответ Skydive"
                    if !localOnly { desk.updateAutomatic(.empty) }
                } else if localOnly {
                    desk.diagnostic = "Проверка стабильности · блоков \(captions.count)"
                }
            } catch let issue as Caption.Problem {
                guard id == desk.workflowID else { return }
                desk.recordObservation(rejected: true)
                queue.invalidate()
                desk.diagnostic = issue.rawValue
                if !localOnly { desk.updateAutomatic(.unsafeRegion) }
            } catch let status as Status {
                guard id == desk.workflowID else { return }
                if status != .stale {
                    desk.recordObservation(rejected: [.unsafeRegion, .uncertain, .unavailable, .sensitive].contains(status))
                    queue.invalidate()
                }
                desk.diagnostic = localOnly ? status.rawValue : nil
                if !localOnly { desk.updateAutomatic(status) }
            }
            // Целевой период включает время обработки кадра. Одновременно читаем только один.
            let delay = Duration.milliseconds(idle ? 90 : 40) - frameStart.duration(to: .now)
            if delay > .zero { try await Task.sleep(for: delay) }
        }
    }
}
