import Foundation
import Testing
import Speech
@testable import Harness

@MainActor struct AdmissionTests {
    @Test func quotaAndFreshness() throws {
        let initial: Admission = try load("admission")
        let winning = try fixture("skydive-pass")
        let expected = try attempt()
        let cases: [(String, Bool, (inout Admission) -> Void)] = [
            ("30%, возраст 29 с", true, { _ in }),
            ("30%, возраст 0 с", true, { $0.quota?.checkedAt = 1000 }),
            ("50% расхода", true, { $0.quota?.primary.usedPercent = 50 }),
            ("0%", false, { $0.quota?.primary.usedPercent = 100 }),
            ("29%", true, { $0.quota?.primary.usedPercent = 71 }),
            ("29,99%", true, { $0.quota?.primary.usedPercent = 70.01 }),
            ("85% и 20%", true, {
                $0.quota?.primary.usedPercent = 15
                $0.quota?.secondary?.usedPercent = 80
            }),
            ("30 секунд", false, { $0.quota?.checkedAt = 970 }),
            ("из будущего", false, { $0.quota?.checkedAt = 1001 }),
            ("нет данных", false, { $0.quota = nil }),
            ("нет второго окна", false, { $0.quota?.secondary = nil }),
            ("неприменимое окно", true, { $0.quota?.secondary = nil; $0.quota?.secondaryApplies = false }),
            ("ограничение аккаунта", false, { $0.quota?.ordinaryUsageAllowed = false }),
            ("ограничение расходов", false, { $0.quota?.spendControlReached = true }),
            ("чужая квота", false, { $0.quota?.limitId = "other" }),
            ("окно сброшено", false, { $0.quota?.primary.resetsAt = 1000 }),
            ("длительность", false, { $0.quota?.secondary?.windowDurationMins = 0 }),
            ("процент вне диапазона", false, { $0.quota?.primary.usedPercent = -5 }),
            ("фокус", false, { $0.stableFocus = false }),
            ("панель закрыта", false, { $0.panelReady = false }),
            ("пробелы в черновике", false, { $0.editorEmpty = "   ".isEmpty })
        ]
        for (label, sky, change) in cases {
            var candidate = initial
            change(&candidate)
            #expect(candidate.accepts(.skydive) == sky, "\(label)")
            #expect(candidate.accepts(.native) != sky, "\(label)")
            var emitted = 0
            let adapter = EventAdapter { _ in emitted += 1 }
            let decision = adapter.finished(winning, expected: expected, admission: candidate)
            #expect(decision == (sky ? .success(.passed) : .failure(.route)), "\(label)")
            #expect(emitted == (sky ? 1 : 0))
            candidate.skydiveOnly = true
            #expect(!candidate.accepts(.native))
            #expect(candidate.accepts(.skydive) == sky)
        }
    }

    @Test func noSecondHandoff() throws {
        let blocked: [(inout Admission) -> Void] = [
            { $0.unresolvedAttempt = true }, { $0.handedOff = true }, { $0.alreadyProved = true },
            { $0.ready = false }, { $0.prepared = false }, { $0.exclusive = false },
            { $0.conversationActive = true }, { $0.microphoneOff = false }
        ]
        for change in blocked {
            var candidate: Admission = try load("admission")
            change(&candidate)
            #expect(!candidate.accepts(.skydive))
            candidate.quota = nil
            #expect(!candidate.accepts(.native))
        }
    }
}
