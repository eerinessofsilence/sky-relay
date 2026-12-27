import Foundation

/// Один экземпляр на непрерывный сеанс. Внутри только завершённые реплики.
/// Громкость и скорость применяются после кэша, уже на устройстве.
@MainActor package final class CaptionAudioCache {
    struct Key: Equatable {
        let text: String
        let voice: Voice?
        let language: String?
    }

    private var entries: [(Key, Data)] = []
    private var history = [Key]()

    package func recent(_ number: Int) -> (Data, SpokenLanguage)? {
        guard (1...16).contains(number), number <= history.count else { return nil }
        let key = history[history.count - number]
        guard let language = SpokenLanguage(rawValue: key.language ?? ""),
              let data = entries.first(where: { $0.0 == key })?.1 else { return nil }
        return (data, language)
    }

    private let capacity = 12 * 1024 * 1024
    private var bytes = 0
    package init() {}

    func lookup(_ key: Key) -> Data? {
        guard let i = entries.firstIndex(where: { $0.0 == key }) else { return nil }
        let hit = entries.remove(at: i)
        entries.append(hit)
        return hit.1
    }

    func store(_ data: Data, for key: Key) {
        guard !data.isEmpty, data.count <= capacity else { return }
        if let i = entries.firstIndex(where: { $0.0 == key }) {
            bytes -= entries.remove(at: i).1.count
        }
        while entries.count >= 16 || bytes + data.count > capacity {
            let removed = entries.removeFirst()
            bytes -= removed.1.count
            history.removeAll { $0 == removed.0 }
        }
        bytes += data.count
        entries.append((key, data))
        if history.count == 16 { history.removeFirst() }
        history.append(key)
    }
}
