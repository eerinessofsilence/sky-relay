import Foundation
import Testing
import Harness

/// Только проверка инвариантов уже предложенного решения на синтетике.
/// Не выбирает задание, не выдаёт билет и не изменяет остаток.
private struct Queue: Decodable {
    struct Batch: Decodable {
        var items, seconds: Int
        var surface: String
    }
    struct Item: Decodable {
        let id: String
        let priority, seconds: Int
        let ready: Bool
    }
    var remaining: Int
    var batch: Batch
    var pending: [Item]

    func check(_ id: String, surface: String = "settings", p3: Bool = false,
               previous: String = "PASS", nextBatch: Bool = false, explicitlyRequested: Bool = false) -> Bool {
        guard let item = pending.first(where: { $0.id == id }), item.ready,
              item.priority != 3 || p3, previous == "PASS",
              !pending.contains(where: { $0.ready && ($0.priority, $0.seconds) < (item.priority, item.seconds) }),
              remaining >= item.seconds + 3 else { return false }
        if nextBatch { return explicitlyRequested }
        return batch.surface == surface && batch.items < 2 && batch.seconds + item.seconds + 3 <= 30
    }

    func matchesCharge(_ executor: Executor, seconds: Int, timeout: Int,
                       workingMS: Int, itemCount: Int) -> Bool {
        let billed = executor == .native ? 0 : max(timeout, (workingMS + 999) / 1000) + 3
        return seconds == billed && itemCount == batch.items + 1
    }

    func matchesExtension(requested: Int?, newRemaining: Int, started: Bool) -> Bool {
        guard let requested, requested > 0, !started else { return false }
        return newRemaining == remaining + requested
    }
}

struct QueueContractTests {
    @Test func prioritiesAndBatches() throws {
        var queue: Queue = try load("queue")
        #expect(queue.check("p0-short"))
        #expect(!queue.check("waiting"))
        #expect(!queue.check("p1"))
        #expect(!queue.check("p0-long"))
        #expect(!queue.check("p0-short", surface: "other"))
        for outcome in ["RECONCILE", "REVIEW", "FAIL", "BLOCKED", "timeout", "PAUSED", "recover"] {
            #expect(!queue.check("p0-short", previous: outcome))
        }
        queue.batch.items = 2
        #expect(!queue.check("p0-short"))
        #expect(!queue.check("p0-short", nextBatch: true))
        #expect(queue.check("p0-short", nextBatch: true, explicitlyRequested: true))
        queue.batch.items = 1
        queue.batch.seconds = 18
        #expect(queue.check("p0-short"))
        queue.batch.seconds = 19
        #expect(!queue.check("p0-short"))
        queue.batch.seconds = 0
        queue.pending.removeAll { $0.priority != 3 }
        #expect(!queue.check("opt-in"))
        #expect(queue.check("opt-in", p3: true))
        queue.pending.removeAll()
        #expect(!queue.check("opt-in", p3: true))
    }

    @Test func preservedBudgetAndOptIn() throws {
        var queue: Queue = try load("queue")
        queue.pending.removeAll { $0.id == "p0-short" }
        queue.remaining = 14
        #expect(!queue.check("p0-long"))
        #expect(12 + 3 - queue.remaining == 1)
        #expect(!queue.matchesExtension(requested: nil, newRemaining: 60, started: false))
        #expect(!queue.matchesExtension(requested: 10, newRemaining: 24, started: true))
        #expect(!queue.matchesExtension(requested: 10, newRemaining: 60, started: false))
        #expect(queue.matchesExtension(requested: 10, newRemaining: 24, started: false))
        queue.remaining = 15
        #expect(queue.check("p0-long"))
        #expect(queue.matchesCharge(.skydive, seconds: 15, timeout: 12, workingMS: 5200, itemCount: 2))
        #expect(queue.matchesCharge(.skydive, seconds: 16, timeout: 12, workingMS: 12001, itemCount: 2))
        #expect(!queue.matchesCharge(.skydive, seconds: 15, timeout: 12, workingMS: 12001, itemCount: 2))
        #expect(queue.matchesCharge(.native, seconds: 0, timeout: 12, workingMS: 5200, itemCount: 2))
        #expect(!queue.matchesCharge(.native, seconds: 0, timeout: 12, workingMS: 5200, itemCount: 1))
    }
}
