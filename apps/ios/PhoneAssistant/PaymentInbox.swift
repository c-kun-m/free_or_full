import Foundation
import SQLite3

enum PaymentReceipt: String, Sendable {
    case disabled = "尚未允许此来源"
    case ignored = "未匹配交易"
    case missingAmount = "缺少可确认的人民币金额"
    case ambiguous = "交易信息有歧义"
    case noBody = "没有收到通知正文，请检查快捷指令的参数"
    case headerMismatch = "没有匹配微信支付标题，请检查标题和副标题"
    case previewDebit = "识别为支出，检查模式没有保存"
    case previewRefund = "识别为退款，检查模式没有保存"
    case accepted = "已放入待核对"
    case replay = "该投递编号已处理"
    case full = "待核对已满，本次没有保存"
    case unavailable = "本次没有保存，请解锁并检查可用空间后重试"
}

struct PaymentStats: Sendable, Equatable {
    var enabled = false
    var received = 0
    var accepted = 0
    var replayed = 0
    var missing = 0
    var ambiguous = 0
    var overLimit = 0
    var noBody = 0
    var headerMismatch = 0
    var ignored: Int { max(0, received - accepted - replayed - missing - ambiguous - overLimit - noBody - headerMismatch) }
}

struct PaymentReview: Sendable {
    let ids: Set<UUID>
    var duplicateWarningShown = false
    var confirmedEdits: PaymentOverlap?
}

// A confirmation applies to exactly these proposed amounts, times, channels and
// conflicts. Neither the warning nor its acceptance is persisted.
struct PaymentOverlap: LocalizedError, Equatable, Sendable {
    struct Value: Equatable, Sendable {
        let id: UUID
        let fen: Int64
        let instant: Int64
        var channel: PaymentChannel?

        func matches(_ other: Self) -> Bool {
            id != other.id && fen == other.fen && abs(instant - other.instant) <= 120_000
        }
    }
    enum Source: Equatable, Sendable { case batch, inbox, ledger }
    struct Risk: Equatable, Sendable {
        let source: Source
        let proposed: UUID
        let other: Value
    }
    let values: [Value]
    let risks: [Risk]
    var errorDescription: String? { "更正后可能出现重复扣款记录，请核对。" }
    var message: String {
        let amounts = Set(risks.map(\.other.fen)).sorted().map(Yuan.display).joined(separator: "、")
        let matches = Set(risks.map(\.other.id)).count
        return "\(amounts) 在两分钟内匹配到 \(matches) 条同额支出或线索。请确认这些是不同消费。继续会保存本次核对的 \(values.count) 笔支出。"
    }
}

struct PaymentItem: Sendable, Identifiable, Equatable {
    let id: UUID
    let source: PaymentSource
    let match: PaymentMatch
    let date: Date
    let received: Date
    let hasNotificationDate: Bool
    let possibleDuplicate: Bool

    var origin: String {
        source == .bank && match.isWeChat ? "银行 App · 微信渠道" : source.label
    }

    var expense: Expense? {
        guard match.direction == .debit else { return nil }
        // The editable title can be synchronized, so do not encode the
        // notification source or the payment channel in its default value.
        return Expense(id: id, date: date, title: "日常消费", fen: match.fen,
                       source: "import", channel: channel)
    }

    var draft: ExpenseDraft? {
        guard let item = expense else { return nil }
        let warning = (possibleDuplicate ? "附近有同金额支出或线索，可能重复。" : "") +
            "来自\(origin)线索，来源未经验证。\(hasNotificationDate ? "通知" : "接收")时间可能与付款时间不同。"
        return ExpenseDraft(entries: [item], receiptNotice: warning,
                            paymentReview: PaymentReview(ids: [id], duplicateWarningShown: possibleDuplicate))
    }
}

struct PaymentInbox: Sendable {
    enum Filter: String, CaseIterable, Sendable {
        case all = "全部"
        case ready = "普通扣款"
        case duplicate = "疑似重复"
        case refund = "退款"

        func includes(_ item: PaymentItem) -> Bool {
            switch self {
            case .all: true
            case .ready: item.match.direction == .debit && !item.possibleDuplicate
            case .duplicate: item.match.direction == .debit && item.possibleDuplicate
            case .refund: item.match.direction == .refund
            }
        }
    }

    var stats: [PaymentSource: PaymentStats] = [:]
    var items: [PaymentItem] = []

    func items(matching filter: Filter) -> [PaymentItem] {
        filter == .all ? items : items.filter(filter.includes)
    }

    var batchDraft: ExpenseDraft? {
        let entries = Array(items.lazy.filter(Filter.ready.includes).compactMap(\.expense).prefix(10))
        guard entries.count > 1 else { return nil }
        return ExpenseDraft(entries: entries,
            receiptNotice: "这些线索未经验证，时间可能与付款时间不同。请逐项核对。跳过的线索仍留在收件箱，退款和疑似重复项已排除。",
            paymentReview: PaymentReview(ids: Set(entries.map(\.id))))
    }
}

extension DayBook {
    static let paymentLimit = 300

    func setPaymentSource(_ source: PaymentSource, enabled: Bool) throws {
        try connection().write("""
            INSERT INTO payment_sources(source,enabled) VALUES(?,?)
            ON CONFLICT(source) DO UPDATE SET enabled=excluded.enabled
            """, [.text(source.rawValue), .number(enabled ? 1 : 0)])
    }

    func clearPayments() throws {
        try transaction { conn in
            try conn.write("DELETE FROM payment_sources")
            try conn.write("DELETE FROM payment_skips")
            try conn.write("DELETE FROM payment_input_counts")
            try conn.write("DELETE FROM payment_inbox")
            try conn.write("DELETE FROM payment_used")
        }
    }

    func paymentCount() throws -> Int {
        try connection().read("SELECT COUNT(*) FROM payment_inbox", []) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
    }

    // No Shortcut text reaches SQLite. A disabled source is never counted.
    func receivePayment(_ input: PaymentSignal, now: Date = Date(), checkOnly: Bool = false) throws -> PaymentReceipt {
        try transaction { conn in
            let source = Field.text(input.source.rawValue)
            let enabled = try conn.read("SELECT 1 FROM payment_sources WHERE source=? AND enabled=1",
                                        [source]) { _ in true }
            guard !enabled.isEmpty else { return .disabled }
            let inspection = PaymentFilter.inspect(input)
            // Preview the field mapping only. Do not consume a delivery ID,
            // update counters or consult existing candidates or ledger rows.
            if checkOnly {
                switch inspection {
                case .missingBody: return .noBody
                case .headerMismatch: return .headerMismatch
                case .parsed(.ignored): return .ignored
                case .parsed(.ambiguous): return .ambiguous
                case .parsed(.missingAmount): return .missingAmount
                case .parsed(.candidate(let value)): return value.direction == .debit ? .previewDebit : .previewRefund
                }
            }
            let received = try stamp(now)
            try conn.write("UPDATE payment_sources SET received=received+1 WHERE source=?", [source])
            try conn.write("DELETE FROM payment_used WHERE closed<?", [.number(received - 30 * 86_400_000)])
            func skip(_ reason: PaymentReceipt) throws -> PaymentReceipt {
                try conn.write("""
                    INSERT INTO payment_skips(source,missing,ambiguous,over_limit) VALUES(?,?,?,?)
                    ON CONFLICT(source) DO UPDATE SET missing=missing+excluded.missing,
                        ambiguous=ambiguous+excluded.ambiguous,over_limit=over_limit+excluded.over_limit
                    """, [source, .number(reason == .missingAmount ? 1 : 0),
                          .number(reason == .ambiguous ? 1 : 0), .number(reason == .full ? 1 : 0)])
                return reason
            }
            let match: PaymentMatch
            switch inspection {
            case .missingBody, .headerMismatch:
                try conn.write("""
                    INSERT INTO payment_input_counts(source,no_body,wrong_header) VALUES(?,?,?)
                    ON CONFLICT(source) DO UPDATE SET no_body=no_body+excluded.no_body,
                        wrong_header=wrong_header+excluded.wrong_header
                    """, [source, .number(inspection == .missingBody ? 1 : 0),
                          .number(inspection == .headerMismatch ? 1 : 0)])
                return inspection == .missingBody ? .noBody : .headerMismatch
            case .parsed(.ignored): return .ignored
            case .parsed(.ambiguous): return try skip(.ambiguous)
            case .parsed(.missingAmount): return try skip(.missingAmount)
            case .parsed(.candidate(let parsed)): match = parsed
            }
            let key = input.deliveryKey ?? ""
            if !key.isEmpty {
                let seen = try conn.read("""
                    SELECT 1 FROM payment_inbox WHERE delivery=?
                    UNION ALL SELECT 1 FROM payment_used WHERE delivery=? LIMIT 1
                    """, [.text(key), .text(key)]) { _ in true }
                if !seen.isEmpty {
                    try conn.write("UPDATE payment_sources SET replayed=replayed+1 WHERE source=?", [source])
                    return .replay
                }
            }
            guard try paymentCount() < Self.paymentLimit else { return try skip(.full) }
            // A notification timestamp is useful for reconciliation, never a
            // claim about the transaction time. Ignore obviously broken dates.
            let notice = input.notifiedAt.flatMap {
                (-30 * 86_400...300).contains($0.timeIntervalSince(now)) ? $0 : nil
            }
            try conn.write("""
                INSERT INTO payment_inbox(id,source,flow,amount,wechat,stamp,received,has_notice,delivery)
                VALUES(?,?,?,?,?,?,?,?,NULLIF(?,''))
                """, [.text(UUID().uuidString), source, .text(match.direction.rawValue), .number(match.fen),
                      .number(match.isWeChat ? 1 : 0), .number(try stamp(notice ?? now)), .number(received),
                      .number(notice == nil ? 0 : 1), .text(key)])
            try conn.write("UPDATE payment_sources SET accepted=accepted+1 WHERE source=?", [source])
            return .accepted
        }
    }

    func paymentInbox() throws -> PaymentInbox {
        let conn = try connection()
        var inbox = PaymentInbox()
        for (source, stats) in try conn.read("""
            SELECT source,enabled,received,accepted,replayed,missing,ambiguous,over_limit,no_body,wrong_header
            FROM payment_sources LEFT JOIN payment_skips USING(source)
            LEFT JOIN payment_input_counts USING(source)
            """, [], row: { row -> (PaymentSource, PaymentStats) in
                guard let source = PaymentSource(rawValue: String(cString: sqlite3_column_text(row, 0)))
                else { throw BookError.corrupt }
                return (source, PaymentStats(enabled: sqlite3_column_int(row, 1) == 1,
                                            received: Int(sqlite3_column_int64(row, 2)),
                                            accepted: Int(sqlite3_column_int64(row, 3)),
                                            replayed: Int(sqlite3_column_int64(row, 4)),
                                            missing: Int(sqlite3_column_int64(row, 5)),
                                            ambiguous: Int(sqlite3_column_int64(row, 6)),
                                            overLimit: Int(sqlite3_column_int64(row, 7)),
                                            noBody: Int(sqlite3_column_int64(row, 8)),
                                            headerMismatch: Int(sqlite3_column_int64(row, 9))))
            }) {
            inbox.stats[source] = stats
        }
        inbox.items = try conn.read("""
            SELECT p.id,p.source,p.flow,p.amount,p.wechat,p.stamp,p.received,p.has_notice,
                EXISTS(SELECT 1 FROM payment_inbox q WHERE q.id<>p.id AND q.flow=p.flow
                    AND q.amount=p.amount AND q.stamp BETWEEN p.stamp-120000 AND p.stamp+120000)
                OR (p.flow='debit' AND EXISTS(SELECT 1 FROM day_entries e WHERE e.kind='expense'
                    AND e.amount=p.amount AND e.stamp BETWEEN p.stamp-120000 AND p.stamp+120000))
            FROM payment_inbox p ORDER BY p.received DESC,p.id DESC
            """, []) { row in
                let amount = sqlite3_column_int64(row, 3)
                guard let id = UUID(uuidString: String(cString: sqlite3_column_text(row, 0))),
                      let source = PaymentSource(rawValue: String(cString: sqlite3_column_text(row, 1))),
                      let flow = PaymentDirection(rawValue: String(cString: sqlite3_column_text(row, 2))),
                      (1...Yuan.maximum).contains(amount) else { throw BookError.corrupt }
                return PaymentItem(id: id, source: source,
                    match: .init(direction: flow, fen: amount, isWeChat: sqlite3_column_int(row, 4) == 1),
                    date: Date(timeIntervalSince1970: Double(sqlite3_column_int64(row, 5)) / 1_000),
                    received: Date(timeIntervalSince1970: Double(sqlite3_column_int64(row, 6)) / 1_000),
                    hasNotificationDate: sqlite3_column_int(row, 7) == 1,
                    possibleDuplicate: sqlite3_column_int(row, 8) == 1)
            }
        return inbox
    }

    func dismissPayment(_ id: UUID) throws {
        try transaction { try closePayment($0, id: id, debitOnly: false) }
    }

    // Recheck the open sheet inside the write transaction. A second notice
    // or a manual entry may have arrived since the user started reviewing.
    func acceptPayments(_ conn: BookConnection, expenses: [Expense], review: PaymentReview) throws {
        guard (1...10).contains(review.ids.count),
              expenses.allSatisfy({ review.ids.contains($0.id) && $0.source == "import" && $0.revision == 0 }),
              !review.duplicateWarningShown || review.ids.count == 1 else { throw BookError.invalid }
        let snapshot = try paymentInbox()
        for item in expenses {
            guard let original = snapshot.items.first(where: { $0.id == item.id }),
                  original.match.direction == .debit,
                  !original.possibleDuplicate || review.duplicateWarningShown else { throw BookError.changed }
        }
        try checkPaymentEdits(conn, expenses: expenses, snapshot: snapshot, review: review)
        for item in expenses {
            try closePayment(conn, id: item.id, debitOnly: true)
        }
    }

    private func checkPaymentEdits(_ conn: BookConnection, expenses: [Expense],
                                   snapshot: PaymentInbox, review: PaymentReview) throws {
        let submitted = Set(expenses.map(\.id))
        let changed = Set(expenses.compactMap { entry -> UUID? in
            guard let old = snapshot.items.first(where: { $0.id == entry.id }),
                  old.match.fen != entry.fen || old.date != entry.date ||
                  old.expense?.channel != entry.channel else { return nil }
            return entry.id
        })
        guard !changed.isEmpty else { return }
        let values = try expenses.map {
            PaymentOverlap.Value(id: $0.id, fen: $0.fen, instant: try stamp($0.date), channel: $0.channel)
        }
        // Rows skipped in the editor remain in the inbox. Rows being saved
        // together must be compared using their new values, not old amounts.
        let pending = try snapshot.items.filter { $0.match.direction == .debit && !submitted.contains($0.id) }
            .map { PaymentOverlap.Value(id: $0.id, fen: $0.match.fen, instant: try stamp($0.date), channel: $0.channel) }
        var risks: [PaymentOverlap.Risk] = []
        for (i, value) in values.enumerated() {
            for other in values.dropFirst(i + 1) where value.matches(other) {
                risks.append(.init(source: .batch, proposed: value.id, other: other))
            }
            guard changed.contains(value.id) else { continue }
            for other in pending where value.matches(other) {
                risks.append(.init(source: .inbox, proposed: value.id, other: other))
            }
            // Include every matching row. If a second match is inserted
            // behind the newest one, a previous approval must expire too.
            let existing = try conn.read("""
                SELECT id,stamp,json_extract(payload,'$.channel') FROM day_entries WHERE kind='expense' AND amount=?
                    AND stamp BETWEEN ? AND ? ORDER BY stamp DESC,id DESC
                """, [.number(value.fen), .number(value.instant - 120_000),
                      .number(value.instant + 120_000)]) { row -> PaymentOverlap.Value in
                guard let id = UUID(uuidString: String(cString: sqlite3_column_text(row, 0))) else {
                    throw BookError.corrupt
                }
                var channel: PaymentChannel?
                if let code = sqlite3_column_text(row, 2) {
                    guard let known = PaymentChannel(rawValue: String(cString: code)) else { throw BookError.corrupt }
                    channel = known
                }
                return .init(id: id, fen: value.fen, instant: sqlite3_column_int64(row, 1), channel: channel)
            }
            for other in existing {
                risks.append(.init(source: .ledger, proposed: value.id, other: other))
            }
        }
        if !risks.isEmpty {
            let warning = PaymentOverlap(values: values, risks: risks)
            guard warning == review.confirmedEdits else { throw warning }
        }
    }

    // Must run inside the same transaction as any ledger and outbox writes.
    func closePayment(_ conn: BookConnection, id: UUID, debitOnly: Bool) throws {
        let key = Field.text(id.uuidString)
        try conn.write("""
            INSERT INTO payment_used(delivery,closed)
            SELECT delivery,? FROM payment_inbox WHERE id=? AND delivery IS NOT NULL
            """, [.number(try stamp(Date())), key])
        try conn.write("DELETE FROM payment_inbox WHERE id=? AND (?=0 OR flow='debit')",
                       [key, .number(debitOnly ? 1 : 0)])
        guard sqlite3_changes(conn.db) == 1 else { throw BookError.changed }
    }
}
