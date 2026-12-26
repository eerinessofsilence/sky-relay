import CryptoKit
import Foundation
import Speech

package enum Rejection: Error, Equatable {
    case schema, source, active, identity, route, unsettled, delivery, conflict, proof, gate, duplicate, unavailable
}

/// Только исходящий пакет. Декодирование произвольного события не даёт права на отправку.
package struct VerifiedNotice: Encodable {
    package let version: Int
    package let event: Phrase
    package let eventID: String
    package let ticketKey: String?
    enum CodingKeys: String, CodingKey { case version, event, eventID = "event_id" }

    package static func ticket(run: String, id: String) throws -> String {
        guard !run.isEmpty, !id.isEmpty else { throw Rejection.identity }
        let identity = try JSONEncoder().encode([run, id])
        return SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
    }

    fileprivate init(_ event: Phrase, key: [String]) throws {
        version = 1
        self.event = event
        let encoded = try JSONEncoder().encode(key)
        if key.first == "finish" || (key.first == "recorded" && event == .started) {
            ticketKey = try Self.ticket(run: key[1], id: key[2])
        } else { ticketKey = nil }
        eventID = SHA256.hash(data: encoded).map { String(format: "%02x", $0) }.joined()
    }
}

/// Один экземпляр на процесс координатора. Без чтения журналов и без очереди повторов.
@MainActor package final class EventAdapter {
    private var seen = Set<[String]>()
    private let deliver: (VerifiedNotice) throws -> Void

    package init(deliver: @escaping (VerifiedNotice) throws -> Void) {
        self.deliver = deliver
    }

    /// Только типизированный вызов из координатора после фиксации факта.
    package func recorded(_ milestone: Milestone, run: String) -> Result<Phrase, Rejection> {
        submit {
            guard !run.isEmpty else { throw Rejection.identity }
            let (event, id) = try milestone.verified(run: run)
            if event == .started || event == .native {
                guard !seen.contains(["finish", run, id]) else { throw Rejection.duplicate }
            }
            return (event, ["recorded", run, id, event.rawValue])
        }
    }

    package func finished(_ data: Data, expected: Attempt, admission: Admission) -> Result<Phrase, Rejection> {
        submit {
            let receipt: Finish = try decode(data)
            let event = try receipt.event(expected: expected, admission: admission)
            // У билета один итог, даже при повторной передаче с изменённым вердиктом.
            return (event, ["finish", expected.run, expected.ticket])
        }
    }

    package func phase(_ data: Data, expected: PhaseRequirements) -> Result<Phrase, Rejection> {
        submit {
            let report: PhaseReport = try decode(data)
            let event = try report.event(expected: expected)
            let p = expected.project
            return (event, ["phase", p.root, p.worktree, p.build, p.phase ?? "", event.rawValue])
        }
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        guard data.count <= 64 * 1024 else { throw Rejection.schema }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch let failure as Rejection { throw failure }
        catch { throw Rejection.schema }
    }

    private func submit(_ validate: () throws -> (Phrase, [String])) -> Result<Phrase, Rejection> {
        do {
            let (event, key) = try validate()
            guard seen.insert(key).inserted else { return .failure(.duplicate) }
            // Фиксируем попытку до вызова приёмника. Сбой или выключенный звук не догоняем.
            let notice = try VerifiedNotice(event, key: key)
            do { try deliver(notice) }
            catch { return .failure(.unavailable) }
            return .success(event)
        } catch let reason as Rejection {
            return .failure(reason)
        } catch { return .failure(.schema) }
    }
}
