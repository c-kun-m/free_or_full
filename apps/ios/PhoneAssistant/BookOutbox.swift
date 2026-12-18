import Foundation
import SQLite3

// A single opt-in binding for the phone's daybook. A lease changes on every
// pause or resume so a delayed response cannot mutate a new pairing.
extension DayBook {
    func hasMirror(_ conn: BookConnection) throws -> Bool {
        try !conn.read("SELECT 1 FROM book_setup WHERE slot=1", []) { _ in true }.isEmpty
    }
    func mirrorStatus() throws -> MirrorStatus {
        let conn = try connection()
        return try conn.read("""
            SELECT binding,enabled,cursor,verified,(SELECT count(*) FROM book_outbox),
              (SELECT count(*) FROM book_versions WHERE conflict IS NOT NULL)
            FROM book_setup WHERE slot=1
            """, []) { row -> MirrorStatus in
                let ms = sqlite3_column_int64(row, 3)
                return MirrorStatus(binding: String(cString: sqlite3_column_text(row, 0)),
                    enabled: sqlite3_column_int(row, 1) != 0, pending: Int(sqlite3_column_int64(row, 4)),
                    conflicts: Int(sqlite3_column_int64(row, 5)), cursor: sqlite3_column_int64(row, 2),
                    verified: ms == 0 ? nil : Date(timeIntervalSince1970: Double(ms)/1000))
            }.first ?? MirrorStatus()
    }

    func enableMirror(binding: String) throws {
        guard !binding.isEmpty, binding.utf8.count <= 96 else { throw MirrorError.invalid }
        try transaction { conn in
            let lease = UUID().uuidString
            if try hasMirror(conn) {
                guard try mirrorStatus().binding == binding else { throw MirrorError.disabled }
                try conn.write("UPDATE book_setup SET enabled=1,lease=? WHERE slot=1", [.text(lease)])
                return
            }
            try conn.write("INSERT INTO book_setup VALUES(1,?,1,?,0,0)", [.text(binding),.text(lease)])
            // Seed only the latest revision. Never backfill previous edits.
            var after = ""
            while true {
                let page = try conn.read("""
                    SELECT payload,revision,id FROM day_entries WHERE kind='expense' AND id>?
                    ORDER BY id LIMIT 100
                    """, [.text(after)]) { try decode(Expense.self, $0) }
                for item in page {
                    try enqueue(conn, item.id, item)
                    after = item.id.uuidString
                }
                if page.count < 100 { break }
            }
        }
    }
    func pauseMirror(binding: String, detach: Bool = false) throws {
        try transaction { conn in
            guard try mirrorStatus().binding == binding else { throw MirrorError.disabled }
            if detach {
                try conn.write("DELETE FROM book_setup")
                try conn.write("DELETE FROM book_versions")
                try conn.write("DELETE FROM book_outbox")
            } else {
                try conn.write("UPDATE book_setup SET enabled=0,lease=? WHERE slot=1", [.text(UUID().uuidString)])
            }
        }
    }

    func session(_ binding: String) throws -> BookLease? {
        try connection().read("SELECT lease FROM book_setup WHERE binding=? AND enabled=1", [.text(binding)]) {
            BookLease(binding: binding, lease: String(cString: sqlite3_column_text($0, 0)))
        }.first
    }
    @discardableResult func check(_ lease: BookLease) throws -> Int64 {
        let result = try connection().read("SELECT cursor FROM book_setup WHERE binding=? AND lease=? AND enabled=1",
            [.text(lease.binding), .text(lease.lease)]) { sqlite3_column_int64($0, 0) }
        guard let current = result.first else { throw MirrorError.disabled }
        return current
    }

    // Called inside exactly the same transaction as the corresponding edit.
    func enqueue(_ conn: BookConnection, _ id: UUID, _ item: Expense?) throws {
        let key = Field.text(id.uuidString)
        if item == nil {
            // A delete must not retransmit the contents of an old pending put.
            // If that put reached the computer meanwhile, reconcile its version.
            try conn.write("DELETE FROM book_outbox WHERE id=?", [key])
        }
        let base = try conn.read("""
            SELECT coalesce((SELECT max(base)+1 FROM book_outbox WHERE id=?),
                (SELECT revision FROM book_versions WHERE id=?),0)
            """, [key,key]) { sqlite3_column_int64($0, 0) }.first ?? 0
        var fields = [Field.text(UUID().uuidString), key, .number(base)]
        if let item {
            let data = try encoder.encode(ExpenseValue(item))
            fields.append(.text(String(decoding: data, as: UTF8.self)))
            try conn.write("INSERT INTO book_outbox(request,id,base,body) VALUES(?,?,?,?)",fields)
        } else {
            try conn.write("INSERT INTO book_outbox(request,id,base) VALUES(?,?,?)",fields)
        }
        try conn.write("UPDATE book_setup SET verified=0 WHERE slot=1")
    }

    func pendingBatch(_ lease: BookLease) throws -> BookBatch {
        try check(lease)
        let rows = try connection().read("""
            SELECT request,id,base,body FROM book_outbox o WHERE NOT EXISTS(
                SELECT 1 FROM book_versions v WHERE v.id=o.id AND v.conflict IS NOT NULL)
            ORDER BY seq LIMIT 25
            """, []) { row -> BookMutation in
                guard let uuid = UUID(uuidString: String(cString: sqlite3_column_text(row, 0))),
                    let id = UUID(uuidString: String(cString: sqlite3_column_text(row, 1))) else { throw BookError.corrupt }
                var data: ExpenseValue?
                if let raw = sqlite3_column_text(row,3) {
                    data = try decoder.decode(ExpenseValue.self, from: Data(bytes: raw, count: Int(sqlite3_column_bytes(row,3))))
                    guard data?.valid == true else { throw BookError.corrupt }
                }
                return BookMutation(request_id: uuid, kind: "expense", action: data == nil ? "delete" : "put",
                                    id: id, base_version: sqlite3_column_int64(row,2), entry: data)
            }
        return BookBatch(operations: rows)
    }

    func saveHead(_ conn: BookConnection, id: UUID, revision: Int64, seq: Int64, conflict: BookChange? = nil) throws {
        let args: [Field] = [.text(id.uuidString), .number(revision), .number(seq)]
        if let conflict {
            let body = String(decoding: try encoder.encode(conflict), as: UTF8.self)
            try conn.write("INSERT OR REPLACE INTO book_versions(id,revision,seq,conflict) VALUES(?,?,?,?)", args + [.text(body)])
        } else {
            try conn.write("INSERT OR REPLACE INTO book_versions(id,revision,seq) VALUES(?,?,?)", args)
        }
    }

    func acknowledge(_ receipt: BookConfirmation, for batch: BookBatch, lease: BookLease) throws {
        guard receipt.receipts.count == batch.operations.count else { throw MirrorError.invalid }
        try transaction { conn in
            try check(lease)
            for (r, op) in zip(receipt.receipts, batch.operations) {
                guard r.matches(op) else { throw MirrorError.invalid }
                let args = [Field.text(r.request_id.uuidString), .text(r.id.uuidString)]
                let exists = try conn.read("SELECT 1 FROM book_outbox WHERE request=? AND id=?", args) { _ in true }
                if exists.isEmpty { continue }
                let known = try conn.read("SELECT revision FROM book_versions WHERE id=? AND conflict IS NULL",
                    [.text(r.id.uuidString)]) { sqlite3_column_int64($0,0) }.first ?? 0
                guard known == op.base_version else { throw MirrorError.changed }
                try conn.write("DELETE FROM book_outbox WHERE request=? AND id=?",args)
                try saveHead(conn, id: r.id, revision: r.version, seq: r.seq)
            }
        }
    }
}
