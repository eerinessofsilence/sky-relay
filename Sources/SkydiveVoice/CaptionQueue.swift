import Foundation
import ReplyRecognition

/// Подтверждение идёт параллельно для видимых блоков. В синтез допускается
/// один элемент за раз, только после проверки актуальности его кадра.
final class CaptionQueue {
    struct Item {
        let caption: Caption
        let since: Duration
        let readyAt: Duration
        fileprivate let number: Int
    }

    private struct Track {
        let number: Int
        var caption: Caption
        var gate = CaptionGate(hopeOnly: false)
        var readyAt: Duration?
        var delivered = false
        var absent: Duration?
        var key: String { CaptionGate.key(caption.reply.text) }
    }

    private var tracks = [Track]()
    private var serial = 0
    private var deliveredKeys = [(key: String, number: Int)]()
    private var activeNumber: Int?
    private var blankSince: Duration?

    func detach() {
        // При замене потока оставляем лишь ключи уже отправленных реплик.
        if !tracks.isEmpty { deliveredKeys = tracks.filter(\.delivered).map { ($0.key, $0.number) } }
        tracks.removeAll()
        blankSince = nil
    }

    func forgetDelivered() { deliveredKeys.removeAll() }

    func invalidate() {
        blankSince = nil
        // Неудачный OCR не подтверждает исчезновение уже прочитанного текста.
        for i in tracks.indices {
            tracks[i].absent = nil
            if !tracks[i].delivered {
                tracks[i].gate = CaptionGate(hopeOnly: false)
                tracks[i].readyAt = nil
            }
        }
    }

    func delivered(_ item: Item) {
        activeNumber = item.number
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

    func observe(_ captions: [Caption], at now: Duration, rejected: [CGRect] = []) -> Item? {
        if captions.isEmpty && rejected.isEmpty {
            let since = blankSince ?? now
            blankSince = since
            if now - since >= .milliseconds(200) { forgetDelivered() }
        } else { blankSince = nil }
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
                let key = CaptionGate.key(caption.reply.text)
                if let j = deliveredKeys.firstIndex(where: { $0.key == key }) {
                    track = Track(number: deliveredKeys.remove(at: j).number, caption: caption, delivered: true)
                } else {
                    serial += 1
                    track = Track(number: serial, caption: caption)
                }
            }
            if !track.delivered {
                if track.readyAt != nil && (track.caption.reply.text != caption.reply.text ||
                                              track.caption.pattern != caption.pattern) {
                    track.gate = CaptionGate(hopeOnly: false)
                    track.readyAt = nil
                }
                if track.readyAt == nil && track.gate.ready(caption, at: now) {
                    track.readyAt = now
                }
            }
            track.caption = caption
            track.absent = nil
            tracks.append(track)
        }
        if !captions.isEmpty && rejected.isEmpty { forgetDelivered() }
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
        guard let next = tracks.filter({ !$0.delivered && CaptionGate.stability(for: $0.caption.reply.text) != nil })
                .min(by: { $0.number < $1.number }), let ready = next.readyAt else { return nil }
        return Item(caption: next.caption, since: next.gate.since, readyAt: ready, number: next.number)
    }
}
