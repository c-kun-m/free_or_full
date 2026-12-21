import Foundation
import SQLite3

enum BookError: LocalizedError, Equatable {
    case unavailable, corrupt, changed, invalid, duplicate
    var errorDescription: String? {
        switch self {
        case .unavailable: "暂时无法打开手机上的记录，请检查存储空间，解锁后重试。"
        case .corrupt: "发现无法读取的本地记录，已停止操作，原数据保留。"
        case .changed: "记录已被修改或删除，请刷新后再试。"
        case .invalid: "记录内容不完整或超出允许范围。"
        case .duplicate: "这一批记录中有重复的编号。"
        }
    }
}

protocol DayEntry: Codable, Identifiable, Equatable, Sendable where ID == UUID {
    static var tableKey: String { get }
    var revision: Int { get set }
    var date: Date { get }
    var valid: Bool { get }
    var indexAmount: Int64 { get }
    var indexGroup: String { get }
}

extension DayEntry {
    var indexAmount: Int64 { 0 }
    var indexGroup: String { "" }
}

enum Field {
    case text(String)
    case number(Int64)
}

// Each connection belongs to one store actor. Statements are synchronous
// and never survive an actor suspension or a transaction boundary.
final class BookConnection {
    let db: OpaquePointer

    init(url: URL?, schema: String = BookConnection.daySchema,
         protection: FileProtectionType = .complete) throws {
        if let url {
            let dir = url.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                attributes: [.protectionKey: protection])
        }
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(url?.path ?? ":memory:", &handle,
                                 SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard rc == SQLITE_OK, let handle else {
            if let handle { sqlite3_close_v2(handle) }
            throw BookError.unavailable
        }
        db = handle
        sqlite3_busy_timeout(db, 1_000)
        guard sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else { throw BookError.unavailable }
        if let url {
            try FileManager.default.setAttributes([.protectionKey: protection], ofItemAtPath: url.path)
        }
    }

    private static let daySchema = """
        PRAGMA journal_mode=WAL;
        PRAGMA secure_delete=ON;
        PRAGMA synchronous=FULL;
        CREATE TABLE IF NOT EXISTS day_entries(
            kind TEXT NOT NULL,id TEXT NOT NULL,revision INTEGER NOT NULL CHECK(revision>0),
            stamp INTEGER NOT NULL,amount INTEGER NOT NULL,category TEXT NOT NULL,
            payload TEXT NOT NULL, PRIMARY KEY(kind,id));
        CREATE INDEX IF NOT EXISTS day_range ON day_entries(kind,stamp DESC,id DESC);
        CREATE INDEX IF NOT EXISTS expense_match ON day_entries(amount,stamp) WHERE kind='expense';
        CREATE INDEX IF NOT EXISTS expense_totals ON day_entries(stamp,category,amount) WHERE kind='expense';
        CREATE INDEX IF NOT EXISTS expense_channel ON day_entries(json_extract(payload,'$.channel'),stamp,category,amount)
            WHERE kind='expense';
        CREATE TABLE IF NOT EXISTS expense_history(
            id TEXT NOT NULL,revision INTEGER NOT NULL,payload TEXT NOT NULL,PRIMARY KEY(id,revision));
        CREATE TABLE IF NOT EXISTS book_setup(
            slot INTEGER PRIMARY KEY CHECK(slot=1),binding TEXT NOT NULL,enabled INTEGER NOT NULL,
            lease TEXT NOT NULL,cursor INTEGER NOT NULL,verified INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS book_versions(
            id TEXT PRIMARY KEY,revision INTEGER NOT NULL,seq INTEGER NOT NULL,conflict TEXT);
        CREATE TABLE IF NOT EXISTS book_outbox(
            seq INTEGER PRIMARY KEY AUTOINCREMENT,request TEXT UNIQUE NOT NULL,
            id TEXT NOT NULL,base INTEGER NOT NULL,body TEXT);
        CREATE INDEX IF NOT EXISTS book_outbox_row ON book_outbox(id,base);
        CREATE TABLE IF NOT EXISTS day_deleted(
            kind TEXT NOT NULL,id TEXT NOT NULL,PRIMARY KEY(kind,id));
        CREATE TABLE IF NOT EXISTS payment_sources(
            source TEXT PRIMARY KEY,enabled INTEGER NOT NULL,received INTEGER NOT NULL DEFAULT 0,
            accepted INTEGER NOT NULL DEFAULT 0,replayed INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS payment_skips(
            source TEXT PRIMARY KEY,missing INTEGER NOT NULL DEFAULT 0,
            ambiguous INTEGER NOT NULL DEFAULT 0,over_limit INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS payment_input_counts(
            source TEXT PRIMARY KEY,no_body INTEGER NOT NULL DEFAULT 0,
            wrong_header INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE IF NOT EXISTS payment_inbox(
            id TEXT PRIMARY KEY,source TEXT NOT NULL,flow TEXT NOT NULL,amount INTEGER NOT NULL CHECK(amount>0),
            wechat INTEGER NOT NULL,stamp INTEGER NOT NULL,received INTEGER NOT NULL,has_notice INTEGER NOT NULL,
            delivery TEXT UNIQUE);
        CREATE INDEX IF NOT EXISTS payment_match ON payment_inbox(flow,amount,stamp);
        CREATE TABLE IF NOT EXISTS payment_used(delivery TEXT PRIMARY KEY,closed INTEGER NOT NULL);
        CREATE INDEX IF NOT EXISTS payment_expiry ON payment_used(closed);
        """
    deinit { sqlite3_close_v2(db) }

    func read<T>(_ sql: String, _ args: [Field], row: (OpaquePointer) throws -> T) throws -> [T] {
        var ptr: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &ptr, nil) == SQLITE_OK, let ptr else { throw BookError.unavailable }
        defer { sqlite3_finalize(ptr) }
        guard sqlite3_bind_parameter_count(ptr) == Int32(args.count) else { throw BookError.invalid }
        for (offset, value) in args.enumerated() {
            let pos = Int32(offset + 1)
            let code: Int32
            switch value {
            case .text(let text):
                code = sqlite3_bind_text(ptr, pos, text, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case .number(let number):
                code = sqlite3_bind_int64(ptr, pos, number)
            }
            guard code == SQLITE_OK else { throw BookError.unavailable }
        }
        var rows: [T] = []
        while true {
            switch sqlite3_step(ptr) {
            case SQLITE_ROW: rows.append(try row(ptr))
            case SQLITE_DONE: return rows
            default: throw BookError.unavailable
            }
        }
    }

    func write(_ sql: String, _ args: [Field] = []) throws {
        _ = try read(sql, args) { _ in throw BookError.invalid }
    }

}

actor DayBook {
    static let shared = DayBook(url: URL.applicationSupportDirectory
        .appending(path: "PrivateDayBook", directoryHint: .isDirectory).appending(path: "daybook.sqlite"))
    private let url: URL?
    private var opened: BookConnection?
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()

    init(url: URL?) { self.url = url }

    func connection() throws -> BookConnection {
        if let opened { return opened }
        let db = try BookConnection(url: url)
        opened = db
        return db
    }

    func close() { opened = nil }

    func transaction<T>(deferred: Bool = false, _ work: (BookConnection) throws -> T) throws -> T {
        let conn = try connection()
        try conn.write(deferred ? "BEGIN DEFERRED" : "BEGIN IMMEDIATE")
        do {
            let result = try work(conn)
            try conn.write("COMMIT")
            return result
        } catch {
            try? conn.write("ROLLBACK")
            throw error
        }
    }

    func decode<T: DayEntry>(_ type: T.Type, _ row: OpaquePointer) throws -> T {
        guard let bytes = sqlite3_column_text(row, 0) else { throw BookError.corrupt }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 0)))
        guard let value = try? decoder.decode(T.self, from: data), value.valid,
              value.revision == Int(sqlite3_column_int64(row, 1)),
              value.id.uuidString == String(cString: sqlite3_column_text(row, 2)) else { throw BookError.corrupt }
        return value
    }

    func one<T: DayEntry>(_ type: T.Type, id: UUID) throws -> T? {
        try connection().read("SELECT payload,revision,id FROM day_entries WHERE kind=? AND id=?",
            [.text(T.tableKey), .text(id.uuidString)]) { try decode(type, $0) }.first
    }

    // Zero means a new entry. A lost response can repeat exactly the same
    // operation, but an old editor cannot overwrite or resurrect a record.
    @discardableResult func save<T: DayEntry>(_ entries: [T], accepting review: PaymentReview? = nil) throws -> [T] {
        try transaction { conn in try saveBatch(entries, accepting: review, in: conn) }
    }

    // The caller holds the write transaction. Sharing this path keeps
    // archive supplements subject to normal revision, history and sync rules.
    @discardableResult
    func saveBatch<T: DayEntry>(_ entries: [T], accepting review: PaymentReview? = nil,
                                in conn: BookConnection) throws -> [T] {
        guard (1...500).contains(entries.count), entries.allSatisfy({ $0.valid && (0..<Int.max).contains($0.revision) })
            else { throw BookError.invalid }
        guard Set(entries.map(\.id)).count == entries.count else { throw BookError.duplicate }
        if let review {
            guard let expenses = entries as? [Expense] else { throw BookError.invalid }
            try acceptPayments(conn, expenses: expenses, review: review)
        }
        let copying = T.tableKey == Expense.tableKey ? try hasMirror(conn) : false
        var saved: [T] = []
        for entry in entries {
            var next = entry
            next.revision += 1
            let current = try one(T.self, id: entry.id)
            if let current, current == next { saved.append(current); continue }
            guard (current?.revision ?? 0) == entry.revision else { throw BookError.changed }
            let key = [Field.text(T.tableKey), .text(entry.id.uuidString)]
            if current == nil {
                let deleted = try conn.read("SELECT 1 FROM day_deleted WHERE kind=? AND id=?", key) { _ in true }
                guard deleted.isEmpty else { throw BookError.changed }
            }
            if current != nil && T.tableKey == Expense.tableKey {
                try conn.write("""
                    INSERT INTO expense_history(id,revision,payload)
                    SELECT id,revision,payload FROM day_entries WHERE kind=? AND id=?
                    """, key)
            }
            let json = String(decoding: try encoder.encode(next), as: UTF8.self)
            let values: [Field] = [.number(Int64(next.revision)), .number(try stamp(next.date)),
                                   .number(next.indexAmount), .text(next.indexGroup), .text(json)]
            try conn.write("""
                INSERT INTO day_entries(kind,id,revision,stamp,amount,category,payload) VALUES(?,?,?,?,?,?,?)
                ON CONFLICT(kind,id) DO UPDATE SET revision=excluded.revision,stamp=excluded.stamp,
                amount=excluded.amount,category=excluded.category,payload=excluded.payload
                """, key + values)
            saved.append(next)
            if copying, let expense = next as? Expense {
                // A channel edit is still a revision on this phone, but
                // creates no computer event if its wire value is unchanged.
                if let prior = current as? Expense, prior.channel != expense.channel,
                   try ExpenseValue(prior) == ExpenseValue(expense) {
                    continue
                }
                try enqueue(conn, expense.id, expense)
            }
        }
        return saved
    }

    func remove<T: DayEntry>(_ entry: T) throws {
        let key: [Field] = [.text(T.tableKey), .text(entry.id.uuidString)]
        try transaction { conn in
            guard entry.revision > 0, let old = try one(T.self, id: entry.id), old.revision == entry.revision
                else { throw BookError.changed }
            if T.tableKey == Expense.tableKey {
                try conn.write("DELETE FROM expense_history WHERE id=?", [.text(entry.id.uuidString)])
                if try hasMirror(conn) { try enqueue(conn, entry.id, nil) }
            }
            try conn.write("DELETE FROM day_entries WHERE kind=? AND id=?", key)
            try conn.write("INSERT INTO day_deleted(kind,id) VALUES(?,?)", key)
        }
    }

    func stamp(_ date: Date) throws -> Int64 {
        let value = date.timeIntervalSince1970 * 1000
        guard value.isFinite, abs(value) < 1e15 else { throw BookError.invalid }
        return Int64(value.rounded(.down))
    }

    private func range(_ interval: DateInterval) throws -> [Field] {
        [.number(try stamp(interval.start)), .number(try stamp(interval.end))]
    }

    func list<T: DayEntry>(_ type: T.Type, within interval: DateInterval? = nil, limit: Int = 100, offset: Int = 0) throws -> [T] {
        guard (1...1000).contains(limit), offset >= 0 else { throw BookError.invalid }
        var sql = "SELECT payload,revision,id FROM day_entries WHERE kind=?"
        var args: [Field] = [.text(T.tableKey)]
        if let interval {
            sql += " AND stamp>=? AND stamp<?"
            args += try range(interval)
        }
        sql += " ORDER BY stamp DESC,id DESC LIMIT ? OFFSET ?"
        args += [.number(Int64(limit)), .number(Int64(offset))]
        return try connection().read(sql, args) { try decode(type, $0) }
    }

    func history(for id: UUID) throws -> [Expense] {
        try connection().read("""
            SELECT payload,revision,id FROM expense_history WHERE id=? ORDER BY revision DESC LIMIT 20
            """, [.text(id.uuidString)]) { try decode(Expense.self, $0) }
    }

    func candidates(_ correction: ExpenseCorrection, at now: Date) throws -> [Expense] {
        let interval = BookPeriod.day.interval(at: now, offset: correction.offset)
        if correction.titles.isEmpty { return try list(Expense.self, within: interval, limit: 1) }
        let clauses = correction.titles.map { _ in "instr(lower(json_extract(payload,'$.title')),lower(?))>0" }
        var args = try range(interval)
        args += correction.titles.map { Field.text($0) }
        return try connection().read("""
            SELECT payload,revision,id FROM day_entries WHERE kind='expense' AND stamp>=? AND stamp<?
            AND (\(clauses.joined(separator: " OR "))) ORDER BY stamp DESC,id DESC LIMIT 20
            """, args) { try decode(Expense.self, $0) }
    }

    func mayDuplicate(_ reading: ReceiptReading) throws -> Bool {
        let item = reading.expense
        let window = reading.hasDate ?
            DateInterval(start: item.date.addingTimeInterval(-120), duration: 241) :
            BookPeriod.day.interval(at: item.date)
        var args = try range(window)
        args.append(.number(item.fen))
        let hits = try connection().read("""
            SELECT 1 FROM day_entries WHERE kind='expense' AND stamp>=? AND stamp<? AND amount=? LIMIT 1
            """, args) { _ in true }
        return !hits.isEmpty
    }

    func spending(_ interval: DateInterval, through date: Date? = nil) throws -> Spending {
        try spendingGroups([interval], through: date)[0]
    }

    func spendingReport(_ question: SpendingQuestion, at now: Date,
                        calendar: Calendar = BookPeriod.calendar) throws -> SpendingReport {
        let intervals = question.intervals(at: now, calendar: calendar)
        let filter = question.filter
        let pending = question.detail == .pending
        // Keep the ledger, missing tags, and notice counts in one read
        // transaction, including when an App Intent uses a second connection.
        return try transaction(deferred: true) { _ in
            let groups = pending ? Array(repeating: Spending(groups: []), count: intervals.count) :
                try spendingGroups(intervals, filter: filter, through: now)
            let inbox = pending || question.channel != .all ? try paymentInbox() : PaymentInbox()
            let coverage = try intervals.map { span in
                try spendingCoverage(filter, in: span, through: now, inbox: inbox,
                                     countUnmarked: !pending && filter.channel != .all)
            }
            return try SpendingReport(question, intervals: intervals, groups: groups, coverage: coverage,
                                      at: now, timeZone: calendar.timeZone)
        }
    }

    private func spendingCoverage(_ filter: SpendingFilter, in interval: DateInterval, through date: Date,
                                  inbox: PaymentInbox, countUnmarked: Bool) throws -> SpendingCoverage {
        var unmarked = 0
        if countUnmarked && filter.channel != .unmarked {
            var args = [Field]()
            let predicate = try expensePredicate(interval, filter: filter.unmarked, through: date, fields: &args)
            unmarked = try connection().read("SELECT count(*) FROM day_entries WHERE " + predicate, args) {
                Int(sqlite3_column_int64($0, 0))
            }.first ?? 0
        }
        return SpendingCoverage(filter: filter, interval: interval, through: date, inbox: inbox, unmarked: unmarked)
    }

    // Use the same predicate for totals, unknown tags and paged details.
    // The expression index is derived from the canonical Codable payload,
    // including NULL for old rows. No second channel value can fall out of sync.
    private func expensePredicate(_ interval: DateInterval, filter: SpendingFilter,
                                  through date: Date?, fields: inout [Field]) throws -> String {
        let end = try date.map { try stamp($0) + 1 } ?? Int64.max
        fields += [.number(try stamp(interval.start)), .number(min(end, try stamp(interval.end)))]
        var sql = "kind='expense' AND stamp>=? AND stamp<?"
        switch filter.channel {
        case .all: break
        case .only(let channel):
            sql += " AND json_extract(payload,'$.channel')=?"
            fields.append(.text(channel.rawValue))
        case .unmarked:
            sql += " AND json_extract(payload,'$.channel') IS NULL"
        }
        if let category = filter.category {
            sql += " AND category=?"
            fields.append(.text(category.rawValue))
        }
        return sql
    }

    private func spendingGroups(_ intervals: [DateInterval], filter: SpendingFilter = .init(),
                                through date: Date? = nil) throws -> [Spending] {
        guard (1...2).contains(intervals.count) else { throw BookError.invalid }
        var fields = [Field]()
        // With no channel predicate SQLite may prefer day_range(kind,stamp,id)
        // and fetch full payload pages. Expense totals need only this index.
        let indexHint = filter.channel == .all ? "INDEXED BY expense_totals" : ""
        let parts = try intervals.enumerated().map { index, interval in
            let predicate = try expensePredicate(interval, filter: filter, through: date, fields: &fields)
            return """
                SELECT category,count(*),sum(amount),\(index) FROM day_entries \(indexHint)
                WHERE \(predicate) GROUP BY category
                """
        }
        let sql = parts.joined(separator: " UNION ALL ") + " ORDER BY 4,3 DESC,1"
        var result = Array(repeating: [Spending.Group](), count: intervals.count)
        let groups = try connection().read(sql, fields) { row -> (Int, Spending.Group) in
            guard let kind = ExpenseKind(rawValue: String(cString: sqlite3_column_text(row, 0))) else { throw BookError.corrupt }
            let fen = sqlite3_column_int64(row, 2)
            guard fen > 0 else { throw BookError.corrupt }
            return (Int(sqlite3_column_int(row, 3)),
                    .init(kind: kind, count: Int(sqlite3_column_int64(row, 1)), fen: fen))
        }
        var totals = Array(repeating: Int64(0), count: intervals.count)
        for (index, value) in groups {
            guard result.indices.contains(index), value.fen <= Int64.max - totals[index] else { throw BookError.corrupt }
            result[index].append(value)
            totals[index] += value.fen
        }
        return result.map(Spending.init(groups:))
    }

    func overview(_ interval: DateInterval, count: Int) throws -> (Spending, [Expense]) {
        try transaction(deferred: true) { _ in
            (try spending(interval), try list(Expense.self, within: interval, limit: count))
        }
    }

    func expensePage(_ interval: DateInterval, filter: SpendingFilter, through date: Date,
                     limit: Int, offset: Int = 0) throws -> [Expense] {
        guard (1...1000).contains(limit), offset >= 0 else { throw BookError.invalid }
        var args = [Field]()
        let predicate = try expensePredicate(interval, filter: filter, through: date, fields: &args)
        args += [.number(Int64(limit)), .number(Int64(offset))]
        return try connection().read("""
            SELECT payload,revision,id FROM day_entries WHERE \(predicate)
            ORDER BY stamp DESC,id DESC LIMIT ? OFFSET ?
            """, args) { try decode(Expense.self, $0) }
    }

    func ledger(_ interval: DateInterval, filter: SpendingFilter, through date: Date,
                limit: Int, offset: Int = 0) throws -> (Spending, [Expense], SpendingCoverage) {
        try transaction(deferred: true) { _ in
            let totals = try spendingGroups([interval], filter: filter, through: date)[0]
            let items = try expensePage(interval, filter: filter, through: date, limit: limit, offset: offset)
            let status = try spendingCoverage(filter, in: interval, through: date, inbox: paymentInbox(),
                                              countUnmarked: filter.channel != .all || totals.count > 0)
            return (totals, items, status)
        }
    }
}
