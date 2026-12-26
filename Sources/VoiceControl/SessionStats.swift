import Foundation
import Speech

/// Храним только ограниченную выборку длительностей, без текста и идентификаторов.
struct SessionStats {
    private(set) var starts = 0
    private(set) var hits = 0
    private(set) var saved = 0
    private(set) var rejected = 0
    private(set) var requests = 0
    private var rejectedSince: Duration?
    private var counted = false

    private struct Series {
        var values: [Int] = []
        mutating func add(_ interval: Duration) {
            if values.count == 256 { values.removeFirst() }
            values.append(max(0, Int(interval / .milliseconds(1))))
        }
        var summary: [String: Int] {
            let sorted = values.sorted()
            guard let maximum = sorted.last else { return ["count": 0] }
            func p(_ n: Int) -> Int { sorted[(n * sorted.count - 1) / 100] }
            return ["count": sorted.count, "mean": sorted.reduce(0, +) / sorted.count,
                    "p50": p(50), "p95": p(95), "max": maximum, "slow": sorted.filter { $0 > 1500 }.count]
        }
    }

    private var latency = [String: Series]()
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

    mutating func started(elapsed: Duration?, queue: Duration, cachedUnits: Int,
                          first: Duration? = nil, buffer: Duration? = nil, pause: Duration = .zero) {
        starts += 1
        if cachedUnits > 0 { hits += 1; saved += cachedUnits }
        guard let elapsed, elapsed >= .zero else { return }
        latency["total", default: Series()].add(elapsed)
        latency["queue", default: Series()].add(queue)
        if pause > .zero { latency["pause", default: Series()].add(pause) }
        let active = elapsed - queue - pause
        if cachedUnits > 0 {
            latency["cache", default: Series()].add(active)
        } else {
            latency["live", default: Series()].add(active)
            if let first, let buffer, pause == .zero {
                latency["local", default: Series()].add(active - buffer)
                latency["ttfb", default: Series()].add(first)
                latency["buffer", default: Series()].add(buffer - first)
            }
        }
    }

    var summary: [String] {
        let total = latency["total"]?.summary ?? [:]
        let measure = total["mean"].map {
            "средняя \($0) мс · p50 \(total["p50"]!) · p95 \(total["p95"]!) · макс. \(total["max"]!) · дольше 1,5 с \(total["slow"]!) из \(total["count"]!)"
        } ?? "нет замеров"
        var lines = ["Сеанс · стартов \(starts) · запросов \(requests) · кэш \(hits) · сэкономлено \(saved) симв.",
                     "Кадр → плеер · \(measure)",
                     "Возможные пропуски · \(rejected) (эпизоды отказа OCR/фильтра от 300 мс)"]
        let stages = [("local","до POST"), ("ttfb","первые данные"), ("buffer","буфер"),
                      ("queue","очередь"), ("pause","пауза"), ("live","синтез"), ("cache","кэш")]
        let means = stages.compactMap { key, name in
            latency[key]?.summary["mean"].map { "\(name) \($0) мс" }
        }
        if !means.isEmpty { lines.append("Средние, мс · " + means.joined(separator: " · ")) }
        return lines
    }

    func json(_ usage: Usage?, limit: Int?) throws -> String {
        var result: [String: Any] = ["version": 1, "starts": starts, "requests": requests,
            "cacheHits": hits, "savedUnits": saved, "rejectionEpisodes": rejected,
            "latencyMs": latency.mapValues(\.summary), "usage": NSNull()]
        if let usage {
            result["usage"] = ["session": usage.session, "day": usage.day, "month": usage.month,
                               "unknown": usage.unknown, "reportedCost": usage.reportedCost,
                               "measuredUnits": usage.measuredUnits]
        }
        if let limit { result["monthlyLimit"] = limit }
        return String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self)
    }
}
