import Foundation
import SQLite3

package struct Limits: Sendable {
    let reply, session, day, month: Int
    let zone: TimeZone

    package init(reply: Int, session: Int, day: Int, month: Int, zone: TimeZone) {
        self.reply = reply
        self.session = session
        self.day = day
        self.month = month
        self.zone = zone
    }
}

package enum Outcome: Int { case unknown, completed, unsent }
package enum Scope: Hashable { case session, day, month }
package struct Usage: Sendable {
    package let session, day, month, unknown: Int
    // Две величины по одним и тем же завершённым попыткам за месяц.
    package let measuredUnits, reportedCost: Int
    package let lastUnsettled: Bool
}
package protocol Accounting: Sendable {
    func reserve(id: String, session: UUID, count: Int, limits: Limits, now: Date) throws -> Set<Scope>
    func settle(id: String, outcome: Outcome, reported: Int?) throws
}

/// Один файл на профиль расходов. Создание только при явной первичной настройке.
/// Отсутствующий или повреждённый файл при обычном открытии не пересоздаётся.
package struct Ledger: Accounting {
    let file: URL

    package init(file: URL) { self.file = file }

    package func provision(zone: TimeZone) throws {
        guard file.isFileURL else { throw SpeechError.storage }
        let fd = open(file.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else { throw SpeechError.storage }
        close(fd)
        try transaction { db in
            try db.execute("CREATE TABLE profile(zone TEXT NOT NULL) STRICT")
            try db.execute("INSERT INTO profile VALUES(?)", [zone.identifier])
            try db.execute("""
                CREATE TABLE attempts(
                  id TEXT PRIMARY KEY, session TEXT NOT NULL, day INTEGER NOT NULL,
                  amount INTEGER NOT NULL CHECK(amount > 0),
                  outcome INTEGER NOT NULL CHECK(outcome IN (0,1,2)),
                  reported INTEGER CHECK(reported >= 0)
                ) STRICT
                """)
        }
    }

    package func reserve(id: String, session: UUID, count: Int, limits: Limits,
                         now: Date) throws -> Set<Scope> {
        guard count > 0, count <= limits.reply else { throw SpeechError.length }
        return try transaction { db in
            if try db.row("SELECT 1 FROM attempts WHERE id=?", [id]) != nil { throw SpeechError.duplicate }
            let day = try db.period(now, zone: limits.zone)
            let usage = try db.usage(session, day)
            var warnings = Set<Scope>()
            func check(_ scope: Scope, _ used: Int, _ max: Int) throws {
                guard max > 0, used >= 0, used <= max, count <= max - used else { throw SpeechError.limit }
                let threshold = max - max / 5
                if used < threshold && used + count >= threshold { warnings.insert(scope) }
            }
            try check(.session, usage.session, limits.session)
            try check(.day, usage.day, limits.day)
            try check(.month, usage.month, limits.month)
            // До POST резерв уже считается неопределённым, включая аварию процесса.
            try db.execute("INSERT INTO attempts VALUES(?,?,?,?,0,NULL)",
                           [id, session.uuidString, String(day), String(count)])
            return warnings
        }
    }

    package func settle(id: String, outcome: Outcome, reported: Int?) throws {
        try transaction { db in
            try db.execute("UPDATE attempts SET outcome=?, reported=? WHERE id=? AND outcome=0",
                           [String(outcome.rawValue), reported.map(String.init), id])
            guard sqlite3_changes(db.handle) == 1 else { throw SpeechError.storage }
        }
    }

    package func usage(session: UUID, now: Date, zone: TimeZone) throws -> Usage {
        try transaction(readOnly: true) { db in try db.usage(session, db.period(now, zone: zone)) }
    }

    private func transaction<T>(readOnly: Bool = false, _ body: (Database) throws -> T) throws -> T {
        var handle: OpaquePointer?
        guard file.isFileURL else { throw SpeechError.storage }
        // /var на macOS — ссылка. Разрешаем родительский путь, но не ссылку на сам файл.
        guard let parent = realpath(file.deletingLastPathComponent().path, nil) else { throw SpeechError.storage }
        defer { free(parent) }
        let path = String(cString: parent) + "/" + file.lastPathComponent
        let result = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
        defer { sqlite3_close(handle) }
        guard result == SQLITE_OK, let handle else { throw SpeechError.storage }
        let db = Database(handle: handle)
        sqlite3_busy_timeout(handle, 250)
        try db.execute("PRAGMA synchronous=FULL")
        try db.execute(readOnly ? "BEGIN" : "BEGIN IMMEDIATE")
        do {
            guard try db.row("SELECT quick_check='ok' FROM pragma_quick_check LIMIT 1") == [1]
            else { throw SpeechError.storage }
            let value = try body(db)
            try db.execute("COMMIT")
            return value
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }
    }
}

private struct Database {
    let handle: OpaquePointer

    func period(_ date: Date, zone: TimeZone) throws -> Int {
        guard try row("SELECT zone=? FROM profile", [zone.identifier]) == [1] else {
            throw SpeechError.storage
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        guard let y = c.year, let m = c.month, let d = c.day else { throw SpeechError.storage }
        return y * 10000 + m * 100 + d
    }

    func usage(_ session: UUID, _ day: Int) throws -> Usage {
        let values = try row("""
            WITH usage AS (SELECT *, day/100=CAST(? AS INTEGER) AS current_month
                           FROM attempts WHERE outcome<>2)
            SELECT SUM(CASE WHEN session=? THEN amount ELSE 0 END),
                   SUM(CASE WHEN day=? THEN amount ELSE 0 END),
                   SUM(CASE WHEN current_month THEN amount ELSE 0 END),
                   SUM(CASE WHEN outcome=0 THEN amount ELSE 0 END),
                   SUM(CASE WHEN current_month AND reported IS NOT NULL THEN amount ELSE 0 END),
                   SUM(CASE WHEN current_month THEN reported ELSE 0 END)
            FROM usage
            """, [String(day / 100), session.uuidString, String(day)])
        guard let values, values.count == 6 else { throw SpeechError.storage }
        return Usage(session: values[0], day: values[1], month: values[2], unknown: values[3],
                     measuredUnits: values[4], reportedCost: values[5],
                     lastUnsettled: try row("SELECT outcome FROM attempts WHERE outcome<>2 ORDER BY rowid DESC LIMIT 1") == [0])
    }

    func execute(_ sql: String, _ args: [String?] = []) throws {
        guard try row(sql, args) == nil else { throw SpeechError.storage }
    }

    func row(_ sql: String, _ args: [String?] = []) throws -> [Int]? {
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else {
            throw SpeechError.storage
        }
        for (i, value) in args.enumerated() {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard sqlite3_bind_text(statement, Int32(i + 1), value, -1, transient) == SQLITE_OK else {
                throw SpeechError.storage
            }
        }
        switch sqlite3_step(statement) {
        case SQLITE_DONE: return nil
        case SQLITE_ROW:
            return (0..<sqlite3_column_count(statement)).map { Int(sqlite3_column_int64(statement, $0)) }
        default: throw SpeechError.storage
        }
    }
}
