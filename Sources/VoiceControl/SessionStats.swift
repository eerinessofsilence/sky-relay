import Foundation
import Speech

/// Храним только ограниченную выборку длительностей, без текста и идентификаторов.
struct SessionStats {
    private(set) var starts = 0
    private(set) var hits = 0
    private(set) var saved = 0
    private(set) var rejected = 0
    private(set) var requests = 0
    private(set) var startsByLanguage = ["ru": 0, "en": 0]
    private(set) var deviceStarts = 0
    private(set) var last = [String: Int]()
    private(set) var lastSource = ""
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
                    "p50": p(50), "p90": p(90), "over2s": sorted.filter { $0 > 2000 }.count, "p95": p(95), "max": maximum, "slow": sorted.filter { $0 > 1500 }.count]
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
                          first: Duration? = nil, buffer: Duration? = nil, pause: Duration = .zero,
                          language: SpokenLanguage? = nil, device: Bool = false,
                          timing: CaptionTiming? = nil, dispatched: ContinuousClock.Instant? = nil) {
        starts += 1
        if let language { startsByLanguage[language.rawValue, default: 0] += 1 }
        if device { deviceStarts += 1 }
        if cachedUnits > 0 {
            hits += 1
            if !device { saved += cachedUnits }
        }
        lastSource = (device ? "macOS" : "ElevenLabs") + (cachedUnits > 0 ? " · кэш" : "")
        last = [:]
        guard let elapsed, elapsed >= .zero else { return }
        if let timing {
            record("wait", timing.frame.wait)
            record("scan", timing.frame.scan)
            record("ocr", timing.frame.ocr)
            record("stability", timing.stability)
            if let dispatched { record("checks", timing.checksFrom.duration(to: dispatched)) }
        }
        record("total", elapsed)
        record("queue", queue)
        if pause > .zero { record("pause", pause) }
        let active = elapsed - queue - pause
        if cachedUnits > 0 {
            record("cache", active)
        } else {
            record(device ? "device" : "live", active)
            if let first, let buffer, pause == .zero {
                record("local", active - buffer)
                record("ttfb", first)
                record("buffer", buffer - first)
            }
        }
    }

    private mutating func record(_ key: String, _ value: Duration) {
        latency[key, default: Series()].add(value)
        last[key] = max(0, Int(value / .milliseconds(1)))
    }

    static let labels = [("wait","ожидание кадра"), ("scan","разбор"), ("ocr","Vision"),
                         ("stability","стабилизация"), ("queue","очередь"), ("checks","проверки"),
                         ("ttfb","первые данные"), ("buffer","буфер"), ("pause","пауза")]

    var explanation: String {
        guard let total = last["total"] else { return "Нет замеров до плеера" }
        let stages = Self.labels.compactMap { key, name in last[key].map { "\(name) \($0)" } }
        return "\(lastSource) · кадр → плеер \(total) мс\n" + stages.joined(separator: " · ") + " мс"
    }

    var trend: String {
        let levels = Array("▁▂▃▄▅▆▇█")
        return String((latency["total"]?.values ?? []).suffix(24).map { levels[min(7, $0 / 400)] })
    }

    var summary: [String] {
        let total = latency["total"]?.summary ?? [:]
        let measure = total["mean"].map {
            "средняя \($0) мс · p50 \(total["p50"]!) · p90 \(total["p90"]!) · дольше 2 с \(total["over2s"]!) · p95 \(total["p95"]!) · макс. \(total["max"]!) · дольше 1,5 с \(total["slow"]!) из \(total["count"]!)"
        } ?? "нет замеров"
        var lines = ["Сеанс · стартов \(starts) · запросов \(requests) · кэш \(hits) · сэкономлено \(saved) симв.",
                     "Кадр → плеер · \(measure)",
                     "Возможные пропуски · \(rejected) (эпизоды отказа OCR/фильтра от 300 мс)"]
        let stages = Self.labels + [("local","до POST"), ("live","синтез"), ("cache","кэш"), ("device","macOS")]
        let means = stages.compactMap { key, name in
            latency[key]?.summary["mean"].map { "\(name) \($0) мс" }
        }
        if !means.isEmpty { lines.append("Средние, мс · " + means.joined(separator: " · ")) }
        return lines
    }

    func json(_ usage: Usage?, limit: Int?) throws -> String {
        var result: [String: Any] = ["version": 1, "starts": starts, "requests": requests,
            "languages": startsByLanguage, "deviceStarts": deviceStarts, "lastMs": last,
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
