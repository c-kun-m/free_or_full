import Foundation
import CryptoKit
import SQLite3

enum ArchiveProblem: LocalizedError {
    case empty, size, invalid, changed, agendaLimit
    var errorDescription: String? {
        switch self {
        case .empty: "还没有支出、事项或行程可以备份。"
        case .size: "本版支持最多 20,000 条、12 MiB 的完整备份。未截断或修改数据。"
        case .invalid: "文件格式、内容或恢复密钥不正确。手机里的记录没有改变。"
        case .changed: "预览后本机记录或同步设置有变化。请重新核对文件。"
        case .agendaLimit: "恢复后行程将超过 1,000 项。可取消「行程」后再试。"
        }
    }
}

struct ArchiveFile: Sendable {
    let bytes: Data
    let key: String
    let count: Int
}

struct BookArchive: Codable, Sendable {
    static let maxBytes = 12 * 1024 * 1024
    static let maxRows = 20_000
    private static let prefix = Data("PA-DAY-1\n".utf8)
    var version = 1
    var created = Date()
    var expenses: [Expense]
    var activities: [DayActivity]
    var agenda: [AgendaItem]
    var count: Int { expenses.count + activities.count + agenda.count }

    private func check() throws {
        // Keep the existing encrypted envelope. The v2 payload prevents
        // older readers from silently dropping channels on restore.
        guard version == 2 || (version == 1 && expenses.allSatisfy({ $0.channel == nil })),
              created.timeIntervalSince1970.isFinite else { throw ArchiveProblem.invalid }
        guard count > 0 else { throw ArchiveProblem.empty }
        guard count <= Self.maxRows else { throw ArchiveProblem.size }
        func valid<T: DayEntry>(_ rows: [T]) -> Bool {
            Set(rows.map(\.id)).count == rows.count &&
            rows.allSatisfy { $0.valid && $0.revision > 0 && (-62135596800.0..<253402300800.0).contains($0.date.timeIntervalSince1970) }
        }
        guard valid(expenses), valid(activities), valid(agenda),
              expenses.allSatisfy({ $0.title.utf8.count <= 2_048 && ($0.source?.utf8.count ?? 0) <= 48 &&
                                  (-840...840).contains($0.offsetMinutes ?? 0) }) else { throw ArchiveProblem.invalid }
    }

    // A fresh random key and nonce for each file. Only the ciphertext and
    // authenticated format marker leave this view through the file exporter.
    func sealed() throws -> ArchiveFile {
        try check()
        let message = try JSONEncoder().encode(self)
        guard message.count + Self.prefix.count + 28 <= Self.maxBytes else { throw ArchiveProblem.size }
        let key = SymmetricKey(size: .bits256)
        let box = try AES.GCM.seal(message, using: key, authenticating: Self.prefix)
        guard let bytes = box.combined else { throw ArchiveProblem.invalid }
        return ArchiveFile(bytes: Self.prefix + bytes, key: key.withUnsafeBytes { Data($0).base64EncodedString() }, count: count)
    }

    static func open(_ bytes: Data, key: String) throws -> BookArchive {
        guard bytes.count <= maxBytes else { throw ArchiveProblem.size }
        let cleaned = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard bytes.starts(with: prefix), cleaned.utf8.count == 44,
              let data = Data(base64Encoded: cleaned), data.count == 32, data.base64EncodedString() == cleaned else {
            throw ArchiveProblem.invalid
        }
        do {
            let box = try AES.GCM.SealedBox(combined: bytes.dropFirst(prefix.count))
            let plain = try AES.GCM.open(box, using: SymmetricKey(data: data), authenticating: prefix)
            let records = try JSONDecoder().decode(Self.self, from: plain)
            try records.check()
            return records
        } catch { throw ArchiveProblem.invalid }
    }

    static func read(_ url: URL) throws -> Data {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard url.isFileURL, try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw ArchiveProblem.invalid
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var result = Data()
        while let piece = try file.read(upToCount: 64 * 1024), !piece.isEmpty {
            guard result.count + piece.count <= maxBytes else { throw ArchiveProblem.size }
            result.append(piece)
        }
        return result
    }
}

struct ArchivePreview: Sendable {
    fileprivate let entries: BookArchive
    fileprivate let lease: String?
    fileprivate let supplements: [Expense]
    let skipped: Int
    var date: Date { entries.created }
    var expenseCount: Int { entries.expenses.count }
    var channelCount: Int { entries.expenses.lazy.filter { $0.channel != nil }.count }
    var missingChannelCount: Int { supplements.count }
    var activityCount: Int { entries.activities.count }
    var agendaCount: Int { entries.agenda.count }
    var linked: Bool { lease != nil }
}

struct RestoreChoice: Sendable {
    var expenses = true
    var activities = true
    var agenda = true
    var includeMirror = false
    var fillChannels = false
    func additions(_ p: ArchivePreview) -> Int {
        (expenses ? p.expenseCount : 0) + (activities ? p.activityCount : 0) + (agenda ? p.agendaCount : 0)
    }
    func count(_ p: ArchivePreview) -> Int {
        additions(p) + (fillChannels ? p.missingChannelCount : 0)
    }
}

// Export and restore run on the database actor, not the UI thread. Only
// live records are exported. A restored reminder receives a fresh ticket
// and stays paused until the person explicitly schedules it on this phone.
extension DayBook {
    func archive() throws -> ArchiveFile {
        let conn = try connection()
        let stats = try conn.read("""
            SELECT count(*),coalesce(sum(length(CAST(payload AS BLOB))),0)
            FROM day_entries WHERE kind IN ('expense','activity','agenda')
            """, []) { (sqlite3_column_int64($0, 0), sqlite3_column_int64($0, 1)) }
        guard let (count, size) = stats.first, count <= BookArchive.maxRows, size <= BookArchive.maxBytes else {
            throw ArchiveProblem.size
        }
        func all<T: DayEntry>(_ type: T.Type) throws -> [T] {
            try conn.read("SELECT payload,revision,id FROM day_entries WHERE kind=? ORDER BY id",
                          [.text(T.tableKey)]) { try decode(type, $0) }
        }
        let expenses = try all(Expense.self)
        let version = expenses.contains { $0.channel != nil } ? 2 : 1
        let archive = try BookArchive(version: version, expenses: expenses,
                                      activities: all(DayActivity.self), agenda: all(AgendaItem.self))
        guard archive.count == count else { throw ArchiveProblem.changed }
        return try archive.sealed()
    }

    private func mirrorLease(_ conn: BookConnection) throws -> String? {
        try conn.read("SELECT lease FROM book_setup WHERE slot=1", []) {
            String(cString: sqlite3_column_text($0, 0))
        }.first
    }

    private func missing<T: DayEntry>(_ rows: [T], _ conn: BookConnection) throws -> [T] {
        var result: [T] = []
        for start in stride(from: 0, to: rows.count, by: 250) {
            let part = rows[start..<min(start + 250, rows.count)]
            let slots = Array(repeating: "?", count: part.count).joined(separator: ",")
            let arguments = [Field.text(T.tableKey)] + part.map { Field.text($0.id.uuidString) }
            let existing = try conn.read("""
                SELECT id FROM day_entries WHERE kind=? AND id IN (\(slots))
                UNION ALL SELECT id FROM day_deleted WHERE kind=? AND id IN (\(slots))
                """, arguments + arguments) { String(cString: sqlite3_column_text($0, 0)) }
            let blocked = Set(existing)
            result += part.filter { !blocked.contains($0.id.uuidString) }
        }
        return result
    }

    func previewArchive(at url: URL, key: String) throws -> ArchivePreview {
        try previewArchive(BookArchive.read(url), key: key)
    }

    // A new phone can have received the purchase from a paired computer
    // before a local backup is opened. Never join by title, amount or date
    // alone. Also respect a previously tagged row that was explicitly cleared.
    private func channelSupplements(_ rows: [Expense], _ conn: BookConnection) throws -> [Expense] {
        let tagged = rows.filter { $0.channel != nil }
        var result = [Expense]()
        for start in stride(from: 0, to: tagged.count, by: 250) {
            try Task.checkCancellation()
            let batch = tagged[start..<min(start + 250, tagged.count)]
            let slots = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let local = try conn.read("""
                SELECT e.payload,e.revision,e.id FROM day_entries e
                WHERE e.kind='expense' AND e.id IN (\(slots))
                  AND json_extract(e.payload,'$.channel') IS NULL
                  AND NOT EXISTS(SELECT 1 FROM expense_history h WHERE h.id=e.id
                                 AND json_extract(h.payload,'$.channel') IS NOT NULL)
                """, batch.map { .text($0.id.uuidString) }) { try decode(Expense.self, $0) }
            let found = Dictionary(uniqueKeysWithValues: local.map { ($0.id, $0) })
            for archived in batch {
                guard var item = found[archived.id], item.channel == nil,
                      let exact = try? ExpenseValue(item), (try? ExpenseValue(archived)) == exact else { continue }
                item.channel = archived.channel
                result.append(item)
            }
        }
        return result
    }

    func previewArchive(_ bytes: Data, key: String) throws -> ArchivePreview {
        var data = try BookArchive.open(bytes, key: key)
        let count = data.count
        return try transaction(deferred: true) { conn in
            let supplements = try channelSupplements(data.expenses, conn)
            data.expenses = try missing(data.expenses, conn)
            data.activities = try missing(data.activities, conn)
            data.agenda = try missing(data.agenda, conn)
            return ArchivePreview(entries: data, lease: try mirrorLease(conn), supplements: supplements,
                                  skipped: count - data.count)
        }
    }

    @discardableResult func restoreArchive(_ p: ArchivePreview, choice: RestoreChoice) throws -> Int {
        let count = choice.count(p)
        guard count > 0 else { throw ArchiveProblem.empty }
        return try transaction { conn in
            if choice.fillChannels && !p.supplements.isEmpty {
                guard try mirrorLease(conn) == p.lease,
                      try channelSupplements(p.supplements, conn) == p.supplements else { throw ArchiveProblem.changed }
                for start in stride(from: 0, to: p.supplements.count, by: 500) {
                    try Task.checkCancellation()
                    let end = min(start + 500, p.supplements.count)
                    try saveBatch(Array(p.supplements[start..<end]), in: conn)
                }
            }
            if choice.expenses && p.expenseCount > 0 {
                guard try mirrorLease(conn) == p.lease, !p.linked || choice.includeMirror else { throw ArchiveProblem.changed }
            }
            if choice.agenda && p.agendaCount > 0 {
                let n = try conn.read("SELECT count(*) FROM day_entries WHERE kind='agenda'", []) { sqlite3_column_int64($0,0) }.first ?? 0
                guard n + Int64(p.agendaCount) <= 1000 else { throw ArchiveProblem.agendaLimit }
            }
            func insert<T: DayEntry>(_ rows: [T]) throws {
                guard try missing(rows, conn).count == rows.count else { throw ArchiveProblem.changed }
                for var row in rows {
                    try Task.checkCancellation()
                    row.revision = 1
                    let payload = String(decoding: try encoder.encode(row), as: UTF8.self)
                    try conn.write("INSERT INTO day_entries(kind,id,revision,stamp,amount,category,payload) VALUES(?,?,1,?,?,?,?)",
                                   [.text(T.tableKey), .text(row.id.uuidString), .number(try stamp(row.date)),
                                    .number(row.indexAmount), .text(row.indexGroup), .text(payload)])
                    if p.linked, let item = row as? Expense { try enqueue(conn, item.id, item) }
                }
            }
            if choice.expenses { try insert(p.entries.expenses) }
            if choice.activities { try insert(p.entries.activities) }
            if choice.agenda {
                try insert(p.entries.agenda.map { old in
                    var item = old
                    item.paused = true
                    item.ticket = UUID()
                    return item
                })
            }
            return count
        }
    }
}
