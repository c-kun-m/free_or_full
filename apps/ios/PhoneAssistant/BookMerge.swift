import Foundation
import SQLite3

extension DayBook {
    // Applying a remote value never enqueues it again. Local edit versions and
    // remote receipt versions are distinct, especially after an initial import.
    private func install(_ change: BookChange, conn: BookConnection) throws {
        let key = Field.text(change.id.uuidString)
        let current = try one(Expense.self, id: change.id)
        if let entry = change.entry {
            if current != nil {
                try conn.write("""
                    INSERT INTO expense_history(id,revision,payload)
                    SELECT id,revision,payload FROM day_entries WHERE kind='expense' AND id=?
                    """, [key])
            }
            var item = try entry.item(id: change.id, revision: (current?.revision ?? 0) + 1)
            // Remote edits cannot overwrite a phone-only annotation. A new
            // or previously deleted ID has no local channel to inherit.
            item.channel = current?.channel
            let json = String(decoding: try encoder.encode(item), as: UTF8.self)
            try conn.write("DELETE FROM day_deleted WHERE kind='expense' AND id=?", [key])
            try conn.write("""
                INSERT OR REPLACE INTO day_entries(kind,id,revision,stamp,amount,category,payload)
                VALUES('expense',?,?,?,?,?,?)
                """, [key, .number(Int64(item.revision)), .number(try stamp(item.date)),
                       .number(item.fen), .text(item.kind.rawValue), .text(json)])
        } else {
            try conn.write("DELETE FROM expense_history WHERE id=?", [key])
            try conn.write("DELETE FROM day_entries WHERE kind='expense' AND id=?", [key])
            try conn.write("INSERT OR IGNORE INTO day_deleted(kind,id) VALUES('expense',?)", [key])
        }
    }

    @discardableResult func merge(_ page: BookPage, after: Int64, lease: BookLease) throws -> Int {
        try transaction { conn in
            let cursor = try check(lease)
            if page.cursor <= cursor && after < cursor { return 0 }
            guard after == cursor, page.cursor >= cursor, page.changes.count <= 100,
                  page.cursor == (page.changes.last?.seq ?? after),
                  !page.more || !page.changes.isEmpty else { throw MirrorError.invalid }
            var previous = after
            var seen = Set<UUID>()
            var modified = 0
            for change in page.changes {
                guard change.valid, change.seq > previous, seen.insert(change.id).inserted else { throw MirrorError.invalid }
                previous = change.seq
                let key = Field.text(change.id.uuidString)
                let head = try conn.read("SELECT revision,seq,conflict IS NOT NULL FROM book_versions WHERE id=?", [key]) {
                    (sqlite3_column_int64($0, 0), sqlite3_column_int64($0, 1), sqlite3_column_int($0, 2) != 0)
                }.first ?? (0,0,false)
                if change.version <= head.0 {
                    guard change.seq <= head.1 else { throw MirrorError.invalid }
                    continue
                }
                guard change.seq > head.1 else { throw MirrorError.invalid }
                let pending = try conn.read("SELECT request,base FROM book_outbox WHERE id=? ORDER BY seq", [key]) {
                    (String(cString: sqlite3_column_text($0,0)), sqlite3_column_int64($0,1))
                }
                if pending.contains(where: { $0.0 == change.request_id.uuidString && $0.1 + 1 == change.version }) {
                    // Response lost. The current phone value may already be newer.
                    try conn.write("DELETE FROM book_outbox WHERE id=? AND base<?", [key, .number(change.version)])
                } else {
                    let local = try one(Expense.self, id: change.id)
                    let locallyDeleted = try !conn.read("SELECT 1 FROM day_deleted WHERE kind='expense' AND id=?", [key]) { _ in true }.isEmpty
                    if try local.map(ExpenseValue.init) == change.entry {
                        try conn.write("DELETE FROM book_outbox WHERE id=?", [key])
                    } else if !pending.isEmpty || head.2 || (locallyDeleted && change.entry != nil) {
                        try saveHead(conn, id: change.id, revision: change.version, seq: change.seq, conflict: change)
                        continue
                    } else {
                        try install(change, conn: conn)
                        modified += 1
                    }
                }
                try saveHead(conn, id: change.id, revision: change.version, seq: change.seq)
            }
            try conn.write("UPDATE book_setup SET cursor=? WHERE slot=1", [.number(page.cursor)])
            return modified
        }
    }

    func conflicts(binding: String) throws -> [BookConflict] {
        let conn = try connection()
        guard try mirrorStatus().binding == binding else { throw MirrorError.disabled }
        let heads = try conn.read("""
            SELECT conflict FROM book_versions WHERE conflict IS NOT NULL ORDER BY seq LIMIT 20
            """, []) { row -> BookChange in
                let raw = sqlite3_column_text(row, 0)!
                return try decoder.decode(BookChange.self, from: Data(bytes: raw, count: Int(sqlite3_column_bytes(row,0))))
            }
        return try heads.map { BookConflict(local: try one(Expense.self, id: $0.id), remote: $0) }
    }

    func choose(_ conflict: BookConflict, usePhone: Bool, binding: String) throws {
        try transaction { conn in
            guard try conflicts(binding: binding).contains(conflict) else { throw MirrorError.changed }
            let remote = conflict.remote
            try conn.write("DELETE FROM book_outbox WHERE id=?", [.text(conflict.id.uuidString)])
            try saveHead(conn, id: remote.id, revision: remote.version, seq: remote.seq)
            if usePhone { try enqueue(conn, conflict.id, conflict.local) }
            else { try install(remote, conn: conn) }
            try conn.write("UPDATE book_setup SET verified=0 WHERE slot=1")
        }
    }

    func markVerified(_ lease: BookLease) throws {
        try check(lease)
        let state = try mirrorStatus()
        if state.pending == 0 && state.conflicts == 0 {
            try connection().write("UPDATE book_setup SET verified=? WHERE slot=1", [.number(try stamp(Date()))])
        }
    }
}

// The client pulls before retrying so lost receipts can be reconciled without
// resending an old version. A batch never crosses a pause, lease or cursor.
struct BookReplicator: Sendable {
    let book: DayBook
    let remote: any BookRemote

    @discardableResult
    func exchange(for binding: String, limit: Int = 12) async throws -> Int {
        guard let lease = try await book.session(binding) else { return 0 }
        var modified = 0
        var reconcile = false
        for _ in 0..<max(1, min(50, limit)) {
            try Task.checkCancellation()
            let cursor = try await book.check(lease)
            try Task.checkCancellation()
            let page = try await remote.pull(after: cursor)
            try Task.checkCancellation()
            modified += try await book.merge(page, after: cursor, lease: lease)
            if page.more { continue }
            let batch = try await book.pendingBatch(lease)
            if batch.operations.isEmpty { try await book.markVerified(lease); break }
            try Task.checkCancellation()
            do {
                let response = try await remote.push(batch)
                try Task.checkCancellation()
                try await book.acknowledge(response, for: batch, lease: lease)
                reconcile = false
            } catch ClientError.http(409, _) {
                guard !reconcile else { throw MirrorError.changed }
                reconcile = true
            }
        }
        return modified
    }
}
