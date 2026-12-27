import Foundation

/// Время первого принятого кадра конкретной версии плашки. OCR входит в scan.
package struct FrameTiming: Sendable {
    package let wait, scan, ocr: Duration
    package init(wait: Duration = .zero, scan: Duration = .zero, ocr: Duration = .zero) {
        self.wait = max(.zero, wait)
        self.scan = scan
        self.ocr = ocr
    }
}

package struct CaptionTiming: Sendable {
    let frame: FrameTiming
    let stability: Duration
    let checksFrom: ContinuousClock.Instant
    package init(frame: FrameTiming, stability: Duration, checksFrom: ContinuousClock.Instant) {
        self.frame = frame
        self.stability = stability
        self.checksFrom = checksFrom
    }
}

/// Контрольное сравнение использует только временные отметки. Оно не выбирает текст.
package struct GateComparison {
    private var samples = 0
    private var sums = [0, 0, 0]
    private var early = [0, 0]

    package init() {}
    package mutating func record(actual: Duration?, fast: Duration?, aggressive: Duration?) {
        guard let actual else {
            if fast != nil { early[0] += 1 }
            if aggressive != nil { early[1] += 1 }
            return
        }
        samples += 1
        for (i, delay) in [actual, fast ?? actual, aggressive ?? actual].enumerated() {
            sums[i] += Int(delay / .milliseconds(1))
        }
    }

    var report: String {
        let labels = ["Текущее", "На 100 мс раньше", "На 250 мс раньше"]
        let rows = labels.indices.map { i in
            let average = samples == 0 ? "—" : "\(sums[i] / samples) мс"
            return "\(labels[i]) · \(average)" + (i == 0 ? "" : " · риск раннего чтения \(early[i - 1])")
        }
        return (["Стабилизация · \(samples) готовых версий · оценка на тех же кадрах"] + rows +
                ["Риск означает, что текст успел измениться до штатного допуска. Пороги не изменены."]).joined(separator: "\n")
    }
}
