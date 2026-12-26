import Foundation
import Testing
import SQLite3
@testable import Speech

struct LedgerTests {
    @Test func exactlyAtLimit() throws {
        let files = try Scratch()
        let ledger = files.ledger, session = UUID()
        for (count, allowed) in [(500, true), (501, false)] {
            let payload = Payload(text: String(repeating: "я", count: count), model_id: Model.flash.rawValue)
            do {
                _ = try ledger.reserve(id: UUID().uuidString, session: session, count: payload.units,
                                       limits: limits, now: instant)
                #expect(allowed)
            } catch { #expect(!allowed && error as? SpeechError == .length) }
        }
        let special = Payload(text: "я е\u{301}\n🙂", model_id: Model.flash.rawValue)
        #expect(special.units == 7)
        #expect(try ledger.usage(session: session, now: instant, zone: utc).session == 500)
    }

    @Test func competition() async throws {
        let files = try Scratch()
        let file = files.ledger.file
        let counts = await withTaskGroup(of: Bool.self) { group in
            for _ in 1...2 {
                group.addTask {
                    let capped = Limits(reply: 500, session: 500, day: 500, month: 500, zone: utc)
                    return (try? Ledger(file: file).reserve(id: UUID().uuidString, session: UUID(),
                                                           count: 500, limits: capped, now: instant)) != nil
                }
            }
            var count = 0
            for await ok in group where ok { count += 1 }
            return count
        }
        #expect(counts == 1)
        #expect(try files.ledger.usage(session: UUID(), now: instant, zone: utc).month == 500)
    }

    @Test func calendarAndThresholds() throws {
        let files = try Scratch(), session = UUID()
        let capped = Limits(reply: 500, session: 100, day: 100, month: 100, zone: utc)
        let date = Date(timeIntervalSince1970: 1_704_067_200) // 1 января 2024 UTC
        let ledger = files.ledger
        func reserve(_ n: Int, _ when: Date, _ user: UUID) throws -> Set<Scope> {
            try ledger.reserve(id: UUID().uuidString, session: user, count: n, limits: capped, now: when)
        }
        #expect(try reserve(79, date, session).isEmpty)
        #expect(try reserve(1, date, session) == [.session, .day, .month])
        #expect(try reserve(20, date, session).isEmpty)
        #expect(throws: SpeechError.limit) { try reserve(1, date, UUID()) }
        let tomorrow = date.addingTimeInterval(86400)
        #expect(try ledger.usage(session: session, now: tomorrow, zone: utc).day == 0)
        #expect(throws: SpeechError.limit) { try reserve(1, tomorrow, UUID()) }
        let feb = date.addingTimeInterval(31 * 86400)
        #expect(throws: SpeechError.limit) { try reserve(1, feb, session) }
        #expect(try reserve(1, feb, UUID()).isEmpty)
        #expect(throws: SpeechError.storage) {
            try ledger.usage(session: session, now: feb, zone: TimeZone(secondsFromGMT: 3600)!)
        }
    }

    @Test func crashAndDamage() throws {
        let files = try Scratch(), session = UUID(), id = UUID().uuidString
        _ = try files.ledger.reserve(id: id, session: session, count: 12, limits: limits, now: instant)
        let reopened = Ledger(file: files.ledger.file)
        #expect(try reopened.usage(session: session, now: instant, zone: utc).unknown == 12)
        #expect(throws: SpeechError.duplicate) {
            try reopened.reserve(id: id, session: session, count: 12, limits: limits, now: instant)
        }
        #expect(throws: SpeechError.storage) { try reopened.provision(zone: utc) }
        try Data("damaged".utf8).write(to: reopened.file)
        #expect(throws: SpeechError.storage) {
            try reopened.reserve(id: "new", session: session, count: 12, limits: limits, now: instant)
        }
    }
}

extension LedgerTests {
    @Test func snapshotWhileWriterHasReservedLock() throws {
        let files = try Scratch()
        var handle: OpaquePointer?
        let opened = sqlite3_open_v2(files.ledger.file.path, &handle, SQLITE_OPEN_READWRITE, nil)
        defer { sqlite3_close(handle) }
        try #require(opened == SQLITE_OK)
        try #require(sqlite3_exec(handle, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
        defer { sqlite3_exec(handle, "ROLLBACK", nil, nil, nil) }
        let usage = try files.ledger.usage(session: UUID(), now: instant, zone: utc)
        #expect(usage.month == 0 && !usage.lastUnsettled)
    }
}
