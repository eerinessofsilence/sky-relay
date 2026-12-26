import CryptoKit
import Foundation
import LocalChannel

/// Хук не принимает решение о результате хода. Никаких путей, аргументов или текста в сокете.
package enum TurnSignal {
    package static let socketName = "turn.sock"
    package static let limit = 256 * 1024
    private struct Stop: Decodable {
        let hook_event_name: String
        let session_id: String
        let turn_id: String
        let agent_id: String?
        let stop_hook_active: Bool
    }

    package static func digest(_ input: Data) -> Data? {
        guard input.count <= limit, let event = try? JSONDecoder().decode(Stop.self, from: input),
              event.hook_event_name == "Stop", !event.stop_hook_active, event.agent_id == nil,
              [event.session_id, event.turn_id].allSatisfy({ id in
                  (1...128).contains(id.utf8.count) &&
                    id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) ||
                        (97...122).contains($0) || $0 == 45 || $0 == 95 }
              }) else { return nil }
        return Data(SHA256.hash(data: Data((event.session_id + "\n" + event.turn_id).utf8)))
    }

    package static func send(_ input: Data, directory: URL) {
        guard let id = digest(input) else { return }
        let fd = sv_connect_turn(directory.appendingPathComponent(socketName).path)
        guard fd >= 0 else { return }
        defer { close(fd) }
        guard id.withUnsafeBytes({ sv_send(fd, $0.baseAddress, Int32($0.count)) }) == 0 else { return }
        // Не закрываем соединение до проверки UID получателем. Подтверждение
        // относится только к чтению пакета. Повтор при таймауте запрещён.
        var ack: UInt8 = 0
        _ = sv_receive(fd, &ack, 1)
    }
}
