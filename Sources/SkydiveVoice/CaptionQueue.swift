import VoiceControl
import Foundation
import ReplyRecognition

/// Подтверждение идёт параллельно для видимых блоков. В синтез допускается
/// один элемент за раз, только после проверки актуальности его кадра.
final class CaptionQueue {
    struct Item {
        let caption: Caption
        let timing: FrameTiming
        let since: Duration
        let readyAt: Duration
        fileprivate let number: Int
    }

    private struct Track {
        let number: Int
        var caption: Caption
        var gate = CaptionGate(hopeOnly: false)
        var timing = FrameTiming()
        var fast: Duration?
        var aggressive: Duration?
        var readyAt: Duration?
        var delivered = false
        var absent: Duration?
        var key: String { CaptionGate.key(caption.reply.text) }
    }

    var compare: ((Duration?, Duration?, Duration?) -> Void)?
    private var tracks = [Track]()
    private var serial = 0
    private var activeNumber: Int?
    private var baseline: Bool
    var latestOnly: Bool
    init(newOnly: Bool = false, latestOnly: Bool = false) {
        baseline = newOnly
        self.latestOnly = latestOnly
    }

    func detach() {
        // Положение нужно для сопоставления неразборчивой области после обрыва.
        tracks.removeAll { !$0.delivered }
        for i in tracks.indices {
            tracks[i].absent = nil
            tracks[i].caption = tracks[i].caption.withoutPixels()
        }
    }

    func emptyBaseline() { baseline = false }

    func forgetDelivered() { tracks.removeAll { $0.delivered } }

    func invalidate() {
        // Неудачный OCR не подтверждает исчезновение уже прочитанного текста.
        for i in tracks.indices {
            tracks[i].absent = nil
            if !tracks[i].delivered {
                tracks[i].gate = CaptionGate(hopeOnly: false)
                tracks[i].readyAt = nil
                tracks[i].fast = nil
                tracks[i].aggressive = nil
            }
        }
    }

    func delivered(_ item: Item) {
        activeNumber = item.number
        if latestOnly {
            for i in tracks.indices where tracks[i].number < item.number { tracks[i].delivered = true }
        }
        if let i = tracks.firstIndex(where: { $0.number == item.number }) {
            tracks[i].delivered = true
        }
    }

    func ignore(_ item: Item) {
        if let i = tracks.firstIndex(where: { $0.number == item.number }) {
            tracks[i].delivered = true
        }
    }

    func playbackFinished() { activeNumber = nil }

    // Исчезнувший блок ещё 200 мс остаётся среди tracks при мерцании.
    var canReplacePlayback: Bool {
        guard let activeNumber else { return false }
        return !tracks.contains { $0.number == activeNumber }
    }

    func observe(_ captions: [Caption], at now: Duration, rejected: [CGRect] = [], timing: FrameTiming = FrameTiming()) -> Item? {
        var old = tracks
        var matches = [Int?](repeating: nil, count: captions.count)
        var unused = Set(old.indices)
        // Каждая старая плашка сопоставляется максимум один раз. Сначала
        // сохраняем точные позиции, потом учитываем сдвиг всей колонки.
        for fixed in [true, false] {
            for (i, caption) in captions.enumerated() where matches[i] == nil {
                let key = CaptionGate.key(caption.reply.text)
                if let j = old.indices.first(where: {
                    unused.contains($0) && old[$0].key == key &&
                    (!fixed || old[$0].caption.bounds == caption.bounds)
                }) {
                    matches[i] = j
                    unused.remove(j)
                }
            }
        }

        tracks.removeAll(keepingCapacity: true)
        for (i, caption) in captions.enumerated() {
            var track: Track
            if let j = matches[i] {
                track = old[j]
            } else if let j = old.indices.first(where: {
                unused.contains($0) && !old[$0].delivered && old[$0].caption.bounds.intersects(caption.bounds)
            }) {
                // Продолжение набора заменяет незаконченный вариант.
                unused.remove(j)
                track = old[j]
            } else {
                serial += 1
                track = Track(number: serial, caption: caption, delivered: baseline)
            }
            if !track.delivered {
                if track.readyAt != nil && (track.caption.reply.text != caption.reply.text ||
                                              track.caption.pattern != caption.pattern) {
                    track.gate = CaptionGate(hopeOnly: false)
                    track.readyAt = nil
                }
                if track.readyAt == nil {
                    let changed = track.caption.reply.text != caption.reply.text
                    let ready = track.gate.ready(caption, at: now)
                    let elapsed = now - track.gate.since
                    if elapsed == .zero {
                        if changed { compare?(nil, track.fast, track.aggressive) }
                        track.timing = timing
                        track.fast = nil
                        track.aggressive = nil
                    } else if ready {
                        compare?(elapsed, track.fast, track.aggressive)
                        track.fast = nil
                        track.aggressive = nil
                        track.readyAt = now
                    } else if let threshold = track.gate.threshold {
                        if elapsed >= threshold - .milliseconds(100), track.fast == nil { track.fast = elapsed }
                        if elapsed >= threshold - .milliseconds(250), track.aggressive == nil { track.aggressive = elapsed }
                    }
                }
            }
            track.caption = track.delivered ? caption.withoutPixels() : caption
            track.absent = nil
            tracks.append(track)
        }
        if rejected.isEmpty { baseline = false }
        // Одиночное мерцание не создаёт новую платную реплику. Скрытые
        // неподтверждённые фразы никогда не остаются в очереди.
        for j in old.indices where unused.contains(j) && old[j].delivered {
            // Отказ OCR на прежнем месте не означает, что плашку убрали.
            if rejected.contains(where: { $0.intersects(old[j].caption.bounds) }) {
                old[j].absent = nil
                tracks.append(old[j])
                continue
            }
            let start = old[j].absent ?? now
            if now - start < .milliseconds(200) {
                old[j].absent = start
                tracks.append(old[j])
            }
        }
        // Допускаем обход меняющегося черновика после короткой выдержки.
        let candidates = tracks.filter { !$0.delivered && CaptionGate.stability(for: $0.caption.reply.text) != nil }
            .sorted { $0.number < $1.number }
        guard let head = candidates.first, let next = latestOnly ? candidates.last : candidates.first(where: { $0.readyAt != nil }),
              let ready = next.readyAt else { return nil }
        if !latestOnly, next.number != head.number, now - ready < .milliseconds(350) { return nil }
        return Item(caption: next.caption, timing: next.timing, since: next.gate.since, readyAt: ready, number: next.number)
    }
}
