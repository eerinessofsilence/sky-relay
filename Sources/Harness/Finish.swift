import Foundation
import Speech

/// Контекст из исходной попытки. Источник результата передаётся отдельно.
package struct Project: Codable, Equatable {
    var root: String
    var worktree: String
    var target: String
    var build: String
    var phase: String?

    var valid: Bool {
        [root, worktree, target, build].allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            && [32, 40, 64].contains(build.utf8.count) && build.allSatisfy(\.isHexDigit)
            && phase?.trimmingCharacters(in: .whitespacesAndNewlines) != ""
    }
}

package struct Attempt: Codable, Equatable {
    var project: Project
    var run: String
    var ticket: String
    var id: String
    var executor: Executor
    var owner: String
    var job: String?
    var expectsText: Bool

    var valid: Bool {
        project.valid && [run, ticket, id, owner].allSatisfy { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            && (executor == .native ? job == nil : !(job ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

/// Ключ active обязателен. Только явный JSON null доказывает отсутствие активного билета.
struct Inactive: Codable {
    init(from decoder: Decoder) throws {
        guard try decoder.singleValueContainer().decodeNil() else { throw Rejection.active }
    }
    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encodeNil()
    }
}

struct Finish: Codable {
    struct Proof: Codable {
        var before, after: String
        var independent, effectVerified, idle, focusLost, panelLost, unexpectedVoice: Bool
        var distinct: Bool {
            let a = before.trimmingCharacters(in: .whitespacesAndNewlines)
            let b = after.trimmingCharacters(in: .whitespacesAndNewlines)
            return independent && !a.isEmpty && !b.isEmpty && a != b
        }
    }

    struct Outcome: Codable {
        var run, ticket, id, channel, execution, product: String
        var job, method: String?
        var recorded, needs_reconciliation, stop_requested: Bool
        var delivered, expected_found, stopped: Bool?
        var working_ms, reserved_seconds: Int
    }

    struct Observation: Codable {
        var product, execution: String
        var executor: Executor?
    }

    struct Summary: Codable {
        var active: Inactive
        var run, target, build: String
        var phase: String?
        var results: [String: String]
        var observations: [String: Observation]
        var outcome: Outcome
    }

    var version: Int
    var source: String
    var saved: Bool
    var binding: Attempt
    var proof: Proof
    var summary: Summary

    func event(expected: Attempt, admission: Admission) throws -> Phrase {
        guard version == 1, source == "finish", saved else { throw Rejection.source }
        guard expected.valid, binding == expected else { throw Rejection.identity }
        guard admission.matches(expected) else { throw Rejection.route }

        let out = summary.outcome
        guard summary.target == expected.project.target, summary.phase == expected.project.phase,
              summary.build == String(expected.project.build.prefix(12)),
              summary.run == expected.run, out.run == expected.run, out.ticket == expected.ticket,
              out.id == expected.id, out.job == expected.job,
              let verdict = summary.results[expected.id], let evidence = summary.observations[expected.id],
              evidence.product == out.product, evidence.execution == out.execution,
              out.working_ms >= 0 else { throw Rejection.identity }

        guard out.recorded, !out.needs_reconciliation, !out.stop_requested,
              !proof.unexpectedVoice, !proof.panelLost else { throw Rejection.unsettled }
        switch expected.executor {
        case .skydive:
            guard evidence.executor == .skydive, proof.idle, out.channel == "text",
                  out.reserved_seconds > 0, out.delivered == true,
                  out.method == "text_button" || out.method == "text_return" else { throw Rejection.delivery }
            if out.execution == "timeout", out.stopped == true, verdict == "BLOCKED" {
                return .timeout
            }
            guard out.execution == "completed", out.stopped != true else { throw Rejection.unsettled }
        case .native:
            // В исходном Q finish у нативной записи executor в observations может отсутствовать.
            guard evidence.executor == nil || evidence.executor == .native,
                  out.execution == "computer_use", out.channel == "computer_use",
                  out.reserved_seconds == 0, out.working_ms == 0, out.method == nil,
                  out.delivered == nil, out.expected_found == nil, out.stopped == nil else {
                throw Rejection.delivery
            }
        }

        if proof.focusLost {
            guard verdict == "BLOCKED" else { throw Rejection.unsettled }
            return .focus
        }
        guard verdict == out.product else { throw Rejection.conflict }
        switch verdict {
        case "BLOCKED": return .blocked
        case "FAIL":
            guard proof.effectVerified, proof.distinct else { throw Rejection.proof }
            return .failed
        case "PASS":
            guard proof.distinct, proof.effectVerified else { throw Rejection.proof }
            if expected.executor == .skydive, expected.expectsText, out.expected_found != true {
                throw Rejection.proof
            }
            return .passed
        default: throw Rejection.conflict
        }
    }
}
