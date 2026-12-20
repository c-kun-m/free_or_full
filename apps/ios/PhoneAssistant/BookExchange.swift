import Foundation

enum MirrorError: LocalizedError, Equatable {
    case disabled, changed, invalid, unsupported
    var errorDescription: String? {
        switch self {
        case .disabled: "账本同步已暂停或绑定已更换。"
        case .changed: "账本在核对期间有改动，请刷新后再选。"
        case .invalid: "账本版本或数据不完整，已保留本地记录。"
        case .unsupported: "这条支出含有暂不支持的内容，请先核对用途和时间。"
        }
    }
}

// Narrow wire representation. Photos, speech, recognition text, reminders,
// chat, payment channels and local revision history have no representation
// in this protocol. Titles explicitly written by the user are still shared.
struct ExpenseValue: Codable, Sendable, Equatable {
    let title, currency, category, source: String
    let fen: Int64
    let occurred_ms: Int64
    let offset_minutes: Int

    init(_ item: Expense) throws {
        let time = item.date.timeIntervalSince1970 * 1000
        guard item.valid, (-62135596800000.0..<253402300800000.0).contains(time) else { throw MirrorError.unsupported }
        title = item.title
        currency = "CNY"
        category = item.kind.rawValue
        fen = item.fen
        occurred_ms = Int64(time.rounded())
        offset_minutes = item.offsetMinutes ?? TimeZone.current.secondsFromGMT(for: item.date) / 60
        source = item.source ?? "manual"
        guard valid else { throw MirrorError.unsupported }
    }
    var valid: Bool {
        currency == "CNY" && (1...Yuan.maximum).contains(fen) && ExpenseKind(rawValue: category) != nil &&
            (-62135596800000..<253402300800000).contains(occurred_ms) && (-840...840).contains(offset_minutes) &&
            !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && title.count <= 100 &&
            title.unicodeScalars.count <= 240 && title.unicodeScalars.allSatisfy { $0.properties.generalCategory != .control } &&
            ["manual","command","screenshot","import"].contains(source)
    }
    func item(id: UUID, revision: Int) throws -> Expense {
        guard valid, let kind = ExpenseKind(rawValue: category) else { throw MirrorError.invalid }
        return Expense(id: id, revision: revision, date: Date(timeIntervalSince1970: Double(occurred_ms)/1000),
                       title: title, fen: fen, kind: kind, source: source, offsetMinutes: offset_minutes)
    }
}

struct BookMutation: Codable, Sendable, Equatable {
    let request_id: UUID
    let kind, action: String
    let id: UUID
    let base_version: Int64
    let entry: ExpenseValue?
}
struct BookBatch: Encodable, Sendable {
    let operations: [BookMutation]
}
struct BookReceipt: Codable, Sendable, Equatable {
    let request_id: UUID
    let id: UUID
    let seq, version: Int64
    let deleted: Bool
    func matches(_ op: BookMutation) -> Bool {
        request_id == op.request_id && id == op.id && version == op.base_version + 1 &&
            seq > 0 && deleted == (op.entry == nil)
    }
}
struct BookConfirmation: Codable, Sendable { let receipts: [BookReceipt] }
struct BookChange: Codable, Sendable, Equatable {
    let request_id: UUID
    let id: UUID
    let seq, version: Int64
    let deleted: Bool
    let entry: ExpenseValue?
    var valid: Bool {
        seq > 0 && (1...4_503_599_627_370_497).contains(version) && deleted == (entry == nil)
            && (entry?.valid ?? true)
    }
}
struct BookPage: Codable, Sendable, Equatable {
    let changes: [BookChange]
    let cursor: Int64
    let more: Bool
}
struct BookConflict: Equatable, Identifiable, Sendable {
    let local: Expense?
    let remote: BookChange
    var id: UUID { remote.id }
}
struct BookLease: Equatable, Sendable {
    let binding, lease: String
}
struct MirrorStatus: Equatable, Sendable {
    var binding: String?
    var enabled = false
    var pending = 0
    var conflicts = 0
    var cursor: Int64 = 0
    var verified: Date?
    var attached: Bool { binding != nil }
}

protocol BookRemote: Sendable {
    func pull(after cursor: Int64) async throws -> BookPage
    func push(_ batch: BookBatch) async throws -> BookConfirmation
}
struct CompanionBook: BookRemote {
    let api: any CompanionTransport
    func pull(after cursor: Int64) async throws -> BookPage {
        try await api.post("v2/changes", body: ["after": cursor], as: BookPage.self)
    }
    func push(_ batch: BookBatch) async throws -> BookConfirmation {
        try await api.post("v2/operations", body: batch, as: BookConfirmation.self)
    }
}
