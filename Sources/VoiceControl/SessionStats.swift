import Foundation

/// Счётчики процесса без реплик, звука, идентификаторов и списка событий.
struct SessionStats {
    private(set) var starts = 0
    private(set) var hits = 0
    private(set) var saved = 0
    private(set) var rejected = 0
    private(set) var requests = 0
    private var samples = 0
    private var total = Duration.zero
    private var waiting = Duration.zero
    private var slow = 0
    private var rejectedSince: Duration?
    private var counted = false

    mutating func observation(reject: Bool, at now: Duration) {
        guard reject else { rejectedSince = nil; counted = false; return }
        let since = rejectedSince ?? now
        rejectedSince = since
        if !counted && now - since >= .milliseconds(300) {
            counted = true
            rejected += 1
        }
    }

    mutating func sent() { requests += 1 }

    mutating func started(elapsed: Duration?, queue: Duration, cachedUnits: Int) {
        starts += 1
        if cachedUnits > 0 {
            hits += 1
            saved += cachedUnits
        }
        guard let elapsed, elapsed >= .zero else { return }
        samples += 1
        total += elapsed
        waiting += queue
        if elapsed > .milliseconds(1500) { slow += 1 }
    }

    var summary: [String] {
        func average(_ time: Duration) -> String {
            samples == 0 ? "нет замеров" : "\(Int(time / .milliseconds(1)) / samples) мс"
        }
        return [
            "Сеанс · стартов \(starts) · запросов \(requests) · кэш \(hits) · сэкономлено \(saved) симв.",
            "Кадр → плеер · средняя \(average(total)) · из них очередь \(average(waiting)) · дольше 1,5 с \(slow) из \(samples)",
            "Возможные пропуски · \(rejected) (эпизоды отказа OCR/фильтра от 300 мс)"
        ]
    }
}
