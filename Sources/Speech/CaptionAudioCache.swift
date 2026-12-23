import Foundation

/// Один экземпляр на непрерывный сеанс. Внутри только завершённые реплики.
/// Громкость и скорость применяются после кэша, уже на устройстве.
@MainActor package final class CaptionAudioCache {
    struct Key: Equatable {
        let text: String
        let voice: Voice
        let language: String?
    }

    private var entries: [(Key, Data)] = []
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
            bytes -= entries.removeFirst().1.count
        }
        bytes += data.count
        entries.append((key, data))
    }
}
