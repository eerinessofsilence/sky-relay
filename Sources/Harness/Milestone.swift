import Foundation
import Speech

/// События ведущего процесса, которые не являются итогом QA или завершением фазы.
/// Отдельной строковой команды для их публикации нет.
package enum Milestone {
    case started(Attempt, Admission)
    case nativeRoute(Attempt, Admission)
    case budget(remaining: Int, required: Int)
    case implementation(confirmed: Bool)
    case checks(required: Int, passed: Int, failed: Int)

    func verified(run: String) throws -> (Phrase, String) {
        switch self {
        case let .started(attempt, admission), let .nativeRoute(attempt, admission):
            guard attempt.valid, attempt.run == run, admission.matches(attempt) else { throw Rejection.route }
            if case .nativeRoute = self {
                guard attempt.executor == .native else { throw Rejection.route }
                return (.native, attempt.ticket)
            }
            return (.started, attempt.ticket)
        case let .budget(remaining, required):
            guard remaining >= 0, remaining < required else { throw Rejection.gate }
            return (.budget, run)
        case let .implementation(confirmed):
            guard confirmed else { throw Rejection.gate }
            return (.implemented, run)
        case let .checks(required, passed, failed):
            guard required > 0, required == passed, failed == 0 else { throw Rejection.gate }
            return (.checks, run)
        }
    }
}
