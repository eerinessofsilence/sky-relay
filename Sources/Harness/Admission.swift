import Foundation

package enum Executor: String, Codable {
    case skydive
    case native = "computer_use"
}

/// Снимок координатора непосредственно ПЕРЕД передачей. Отсутствующее второе
/// окно не эквивалентно подтверждённому отсутствию второго лимита.
struct Quota: Codable {
    struct Window: Codable {
        var usedPercent: Double
        var resetsAt: Int
        var windowDurationMins: Int

        func permits(at time: Int) -> Bool {
            resetsAt > time && windowDurationMins > 0 && (0..<100).contains(usedPercent)
        }
    }

    var limitId: String
    var checkedAt: Int
    var ordinaryUsageAllowed: Bool
    var spendControlReached: Bool
    var primary: Window
    var secondaryApplies: Bool
    var secondary: Window?

    func permits(at time: Int) -> Bool {
        guard limitId == "codex", ordinaryUsageAllowed, !spendControlReached,
              checkedAt > 0, checkedAt <= time, time - checkedAt < 30,
              primary.permits(at: time), secondaryApplies == (secondary != nil) else { return false }
        return secondary?.permits(at: time) ?? true
    }
}

/// Проверка уже выбранного маршрута. Здесь нет резервирования и запуска заданий.
package struct Admission: Codable {
    // Координатор связывает допуск с билетом в момент резерва.
    var run, ticket: String
    var at: Int
    var quota: Quota?
    var skydiveOnly: Bool
    var ready: Bool
    var prepared: Bool
    var exclusive: Bool
    var conversationActive: Bool
    var alreadyProved: Bool
    var unresolvedAttempt: Bool
    var handedOff: Bool
    var panelReady: Bool
    var editorEmpty: Bool
    var stableFocus: Bool
    var microphoneOff: Bool

    func matches(_ attempt: Attempt) -> Bool {
        run == attempt.run && ticket == attempt.ticket && accepts(attempt.executor)
    }

    package func accepts(_ executor: Executor) -> Bool {
        guard at > 0, ready, prepared, exclusive, !conversationActive, !alreadyProved,
              !unresolvedAttempt, !handedOff, microphoneOff else { return false }
        let eligible = quota?.permits(at: at) == true && stableFocus && panelReady && editorEmpty
        switch executor {
        case .skydive: return eligible
        case .native: return !skydiveOnly && !eligible
        }
    }
}
