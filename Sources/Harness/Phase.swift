import Foundation
import Speech

/// Обязательные проверки задаёт владелец фазы независимо от её отчёта.
package struct PhaseRequirements: Codable {
    var project: Project
    var ui: Bool
    var humanUAT: Bool
    // Отдельная отметка координатора о ручной приёмке именно этой сборки.
    var acceptedBuild: String?
}

struct PhaseReport: Codable {
    enum Acceptance: String, Codable { case pending, accepted, rejected, notRequired }
    var version: Int
    var project: Project
    var requested, saved, planApproved, planChecked, executionChecked: Bool
    var uiHint, uiSpecApproved, uiVerified: Bool
    var branchChecked, commitsRecorded, summariesChecked: Bool
    var workersSucceeded, allTestsPassed, independentVerification: Bool
    var humanUAT: Acceptance
    var confirmedByGSD: Bool

    func event(expected: PhaseRequirements) throws -> Phrase {
        guard version == 1, requested, saved else { throw Rejection.source }
        guard project.valid, project.phase != nil, project == expected.project else { throw Rejection.identity }
        guard planApproved else { return .user }
        guard planChecked, executionChecked, branchChecked, commitsRecorded, summariesChecked,
              workersSucceeded, allTestsPassed, independentVerification,
              uiHint == expected.ui, !expected.ui || (uiSpecApproved && uiVerified)
        else { throw Rejection.gate }

        if humanUAT == .pending { return .uat }
        guard confirmedByGSD, humanUAT == (expected.humanUAT ? .accepted : .notRequired),
              !expected.humanUAT || expected.acceptedBuild == project.build else { throw Rejection.gate }
        return .complete
    }
}
