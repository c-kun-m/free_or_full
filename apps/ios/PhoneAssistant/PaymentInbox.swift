import Foundation
import SQLite3

enum PaymentReceipt: String, Sendable {
    case disabled = "尚未允许此来源"
    case ignored = "未匹配交易"
    case missingAmount = "缺少可确认的人民币金额"
    case ambiguous = "交易信息有歧义"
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

    var draft: ExpenseDraft? {
        guard match.direction == .debit else { return nil }
        let item = Expense(id: id, date: date, title: match.isWeChat ? "微信消费" : "银行卡消费",
                           fen: match.fen, source: "import")
        let warning = (possibleDuplicate ? "附近有同金额支出或线索，可能重复。" : "") +
            "来自\(origin)线索，来源未经验证。\(hasNotificationDate ? "通知" : "接收")时间可能与付款时间不同。"
        return ExpenseDraft(entries: [item], receiptNotice: warning, paymentID: id)
    }
}

struct PaymentInbox: Sendable {
    var stats: [PaymentSource: PaymentStats] = [:]
    var items: [PaymentItem] = []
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
            try conn.write("DELETE FROM payment_inbox")
            try conn.write("DELETE FROM payment_used")
        }
    }

    func paymentCount() throws -> Int {
        try connection().read("SELECT COUNT(*) FROM payment_inbox", []) { Int(sqlite3_column_int64($0, 0)) }.first ?? 0
    }

    // No Shortcut text reaches SQLite. A disabled source is never counted.
    func receivePayment(_ input: PaymentSignal, now: Date = Date()) throws -> PaymentReceipt {
        try transaction { conn in
            let source = Field.text(input.source.rawValue)
            let enabled = try conn.read("SELECT 1 FROM payment_sources WHERE source=? AND enabled=1",
                                        [source]) { _ in true }
            guard !enabled.isEmpty else { return .disabled }
            let received = try stamp(now)
            try conn.write("UPDATE payment_sources SET received=received+1 WHERE source=?", [source])
            try conn.write("DELETE FROM payment_used WHERE closed<?", [.number(received - 30 * 86_400_000)])
            let match: PaymentMatch
            switch PaymentFilter.parse(input) {
            case .ignored: return .ignored
            case .ambiguous: return .ambiguous
            case .missingAmount: return .missingAmount
            case .candidate(let parsed): match = parsed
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
            guard try paymentCount() < Self.paymentLimit else { return .full }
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
            SELECT source,enabled,received,accepted,replayed FROM payment_sources
            """, [], row: { row -> (PaymentSource, PaymentStats) in
                guard let source = PaymentSource(rawValue: String(cString: sqlite3_column_text(row, 0)))
                else { throw BookError.corrupt }
                return (source, PaymentStats(enabled: sqlite3_column_int(row, 1) == 1,
                                            received: Int(sqlite3_column_int64(row, 2)),
                                            accepted: Int(sqlite3_column_int64(row, 3)),
                                            replayed: Int(sqlite3_column_int64(row, 4))))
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
