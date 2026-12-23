import Foundation
import Testing
import Speech
@testable import Harness

@MainActor struct FinishTests {
    @Test func exactTicketAndMinimalOutput() throws {
        let file = try fixture("skydive-pass")
        let expected = try attempt()
        let gate: Admission = try load("admission")
        var notices: [VerifiedNotice] = []
        let adapter = EventAdapter { notices.append($0) }
        #expect(adapter.finished(file, expected: expected, admission: gate) == .success(.passed))
        #expect(adapter.finished(file, expected: expected, admission: gate) == .failure(.duplicate))
        let first = try #require(notices.first)
        let fields = try #require(JSONSerialization.jsonObject(with: encoded(first)) as? [String: Any])
        #expect(Set(fields.keys) == ["version", "event", "event_id"])
        #expect(fields["version"] as? Int == 1)
        #expect(fields["event"] as? String == "qa_passed")
        #expect(first.eventID.count == 64 && first.eventID.allSatisfy(\.isHexDigit))
        #expect(notices.count == 1)
        let fresh = EventAdapter { notices.append($0) }
        _ = fresh.finished(file, expected: expected, admission: gate)
        #expect(notices.last?.eventID == first.eventID)
        var retry = expected
        retry.ticket = "ticket-retest"
        var saved: Finish = try load("skydive-pass")
        saved.binding = retry
        saved.summary.outcome.ticket = retry.ticket
        #expect(adapter.finished(try encoded(saved), expected: retry, admission: gate) == .failure(.route))
        var newAdmission = gate
        newAdmission.ticket = retry.ticket
        #expect(adapter.finished(try encoded(saved), expected: retry, admission: newAdmission) == .success(.passed))
        #expect(notices.last?.eventID != first.eventID)
    }

    @Test func staleOrConflicting() throws {
        let expected = try attempt()
        let gate: Admission = try load("admission")
        let original: Finish = try load("skydive-pass")
        let changes: [(inout Finish) -> Void] = [
            { $0.version = 0 }, { $0.source = "recover" }, { $0.source = "result" },
            { $0.saved = false }, { $0.binding.project.root += "-old" },
            { $0.binding.project.worktree = "dirty" }, { $0.binding.project.build += "x" },
            { $0.binding.owner = "other" }, { $0.binding.executor = .native },
            { $0.summary.run = "old" }, { $0.summary.build = "old" }, { $0.summary.phase = nil },
            { $0.summary.target = "other" }, { $0.summary.results.removeAll() },
            { $0.summary.results[expected.id] = "BLOCKED" }, { $0.summary.observations.removeAll() },
            { $0.summary.observations[expected.id]?.executor = .native },
            { $0.summary.outcome.job = "other" }, { $0.summary.outcome.id = "other" },
            { $0.summary.outcome.ticket = "previous" }, { $0.summary.outcome.run = "other" },
            { $0.summary.outcome.product = "FAIL" }, { $0.summary.outcome.recorded = false },
            { $0.summary.outcome.stop_requested = true }, { $0.summary.outcome.needs_reconciliation = true },
            { $0.summary.outcome.delivered = nil }, { $0.summary.outcome.channel = "voice" },
            { $0.summary.outcome.method = "return" }, { $0.summary.outcome.expected_found = false },
            { $0.summary.outcome.stopped = true }, { $0.proof.idle = false },
            { $0.proof.independent = false }, { $0.proof.effectVerified = false },
            { $0.proof.after = $0.proof.before }, { $0.proof.before = "   " },
            { $0.proof.focusLost = true }, { $0.proof.panelLost = true }, { $0.proof.unexpectedVoice = true }
        ]
        for (i, change) in changes.enumerated() {
            var candidate = original
            change(&candidate)
            let adapter = EventAdapter { _ in Issue.record("Пропущена подмена №\(i)") }
            if case .success = adapter.finished(try encoded(candidate), expected: expected, admission: gate) {
                Issue.record("Не отклонена подмена №\(i)")
            }
        }
    }

    @Test func noPassOnUncertainDelivery() throws {
        let expected = try attempt()
        let gate: Admission = try load("admission")
        for execution in ["timeout", "uncertain", "cancelled", "lost_receipt", "stop_unconfirmed", "DONE"] {
            var candidate: Finish = try load("skydive-pass")
            candidate.summary.outcome.execution = execution
            candidate.summary.observations[expected.id]?.execution = execution
            let adapter = EventAdapter { _ in Issue.record("Ложный PASS") }
            #expect(adapter.finished(try encoded(candidate), expected: expected, admission: gate) == .failure(.unsettled))
        }
        let adapter = EventAdapter { _ in }
        let timeout = try attempt("timeout")
        var timeoutGate = gate
        timeoutGate.ticket = timeout.ticket
        #expect(adapter.finished(try fixture("timeout"), expected: timeout,
                                 admission: timeoutGate) == .success(.timeout))
    }

    @Test func missingFieldsActiveAndForeignText() throws {
        let expected = try attempt()
        let gate: Admission = try load("admission")
        let adapter = EventAdapter { _ in Issue.record("Нет допустимого источника") }
        let valid = String(decoding: try fixture("skydive-pass"), as: UTF8.self)
        for data in [
            "PASS", "DONE", "OCR: qa_passed", #"{"version":1,"event":"qa_passed","event_id":"spoof"}"#,
            valid.replacingOccurrences(of: #""active": null,"#, with: ""),
            valid.replacingOccurrences(of: #""active": null"#, with: #""active":{"ticket":"other"}"#),
            valid.replacingOccurrences(of: #""recorded": true,"#, with: ""),
            valid.replacingOccurrences(of: #""stop_requested": false,"#, with: ""),
            valid.replacingOccurrences(of: #""recorded": true"#, with: #""recorded": 1"#),
            valid + String(repeating: " ", count: 65536)
        ] {
            if case .success = adapter.finished(Data(data.utf8), expected: expected, admission: gate) {
                Issue.record("Допущен неизвестный формат")
            }
        }
    }

    @Test func nativeRequiresIndependentProof() throws {
        let expected = try attempt("native")
        var gate: Admission = try load("admission")
        gate.ticket = expected.ticket
        gate.quota = nil
        let saved: Finish = try load("native-pass")
        #expect(saved.summary.outcome.job == nil)
        #expect(try saved.event(expected: expected, admission: gate) == .passed)
        let changes: [(inout Finish) -> Void] = [
            { $0.summary.outcome.job = "job" }, { $0.proof.independent = false },
            { $0.summary.outcome.channel = "text" }, { $0.summary.outcome.reserved_seconds = 15 },
            { $0.summary.outcome.execution = "completed" }, { $0.proof.after = $0.proof.before },
            { $0.summary.outcome.delivered = true }, { $0.summary.outcome.expected_found = false },
            { $0.summary.outcome.working_ms = 5200 }, { $0.summary.outcome.stopped = false }
        ]
        for change in changes {
            var candidate = saved
            change(&candidate)
            #expect(throws: Rejection.self) { try candidate.event(expected: expected, admission: gate) }
        }
    }

    @Test func analyticsAndDistinctFailure() throws {
        let expected = try attempt("analytics")
        var gate: Admission = try load("admission")
        gate.ticket = expected.ticket
        var saved: Finish = try load("analytics-blocked")
        #expect(saved.summary.outcome.working_ms == 5200)
        #expect(saved.summary.outcome.execution == "completed")
        #expect(saved.proof.before == "de-390x844-linkedin-5")
        #expect(saved.proof.after == saved.proof.before)
        var played: [Phrase] = []
        let adapter = EventAdapter { played.append($0.event) }
        #expect(adapter.finished(try encoded(saved), expected: expected, admission: gate) == .success(.blocked))
        var afterHandoff = gate
        afterHandoff.handedOff = true
        #expect(!afterHandoff.accepts(.skydive) && !afterHandoff.accepts(.native))

        var changed = saved
        changed.summary.outcome.product = "PASS"
        changed.summary.observations[expected.id]?.product = "PASS"
        changed.summary.results[expected.id] = "PASS"
        changed.summary.outcome.expected_found = true
        changed.proof.effectVerified = true
        #expect(adapter.finished(try encoded(changed), expected: expected, admission: gate) == .failure(.proof))
        changed.proof.after = "de-390x844-linkedin-instagram-10"
        #expect(adapter.finished(try encoded(changed), expected: expected, admission: gate) == .failure(.duplicate))
        saved.proof.focusLost = true
        #expect(try saved.event(expected: expected, admission: gate) == .focus)
        saved.proof.focusLost = false
        saved.summary.outcome.product = "FAIL"
        saved.summary.observations[expected.id]?.product = "FAIL"
        saved.summary.results[expected.id] = "FAIL"
        #expect(throws: Rejection.proof) { try saved.event(expected: expected, admission: gate) }
        saved.proof.effectVerified = true
        saved.proof.after = "observation-error"
        #expect(try saved.event(expected: expected, admission: gate) == .failed)
        #expect(adapter.finished(try encoded(saved), expected: expected, admission: gate) == .failure(.duplicate))
        #expect(played == [.blocked])
    }
}
