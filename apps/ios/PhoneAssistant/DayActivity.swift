import Foundation
import SQLite3

enum ActivityUnit: String, Codable, CaseIterable, Identifiable, Sendable {
    case times = "次", minutes = "分钟", kilometers = "公里", steps = "步", pages = "页"
    case milliliters = "毫升", cups = "杯", sets = "组", items = "个"
    var id: Self { self }
    var fractional: Bool { [.minutes, .kilometers, .cups].contains(self) }
    var icon: String {
        switch self {
        case .minutes: "timer"
        case .kilometers: "figure.run"
        case .steps: "figure.walk"
        case .pages: "book"
        case .milliliters, .cups: "drop"
        case .sets: "dumbbell"
        default: "checkmark.circle"
        }
    }
    static func quantity(_ text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: .widthInsensitive, locale: Locale(identifier: "zh_CN"))
        if trimmed == "半" { return 50 }
        guard trimmed.allSatisfy({ "0123456789.点零〇一二两三四五六七八九十百千".contains($0) })
            else { return nil }
        return Yuan.parse(trimmed)
    }
    static func number(_ amount: Int64) -> String {
        if amount % 100 == 0 { return String(amount / 100) }
        if amount % 10 == 0 { return String(amount / 100) + "." + String(amount % 100 / 10) }
        return Yuan.text(amount)
    }
    func display(_ amount: Int64) -> String { Self.number(amount) + " " + rawValue }
}

// Quantities are hundredths of the selected unit. A unit is part of the
// aggregation key. Water measured in cups cannot silently count as ml.
struct DayActivity: DayEntry {
    static let tableKey = "activity"
    var id = UUID()
    var revision = 0
    var date = Date()
    var title = ""
    var unit: ActivityUnit = .times
    var amount: Int64 = 100
    var note = ""
    var indexAmount: Int64 { amount }
    var indexGroup: String { unit.rawValue + "|" + title }
    var valid: Bool {
        title == Self.clean(title) && (1...32).contains(title.count) && title.utf8.count <= 128 &&
        title.rangeOfCharacter(from: .controlCharacters) == nil && !title.contains("|") &&
        note.count <= 300 && note.utf8.count <= 1200 &&
        (1...999_999_900).contains(amount) && (unit.fractional || amount % 100 == 0) &&
        date.timeIntervalSince1970.isFinite
    }
    static func clean(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ").precomposedStringWithCanonicalMapping
    }
}

struct ActivityDraft: Identifiable {
    let item: DayActivity
    var original: String?
    var id: UUID { item.id }
}

struct ActivityGroup: Identifiable, Equatable, Sendable {
    let title: String
    let unit: ActivityUnit
    let count: Int
    let amount: Int64
    var id: String { unit.rawValue + "|" + title }
    var label: String { title + " " + unit.display(amount) }
}

struct ActivityQuery: Equatable, Sendable {
    var period: BookPeriod
    var offset: Int
    var title: String?
    var unit: ActivityUnit?
    var countOnly = false

    func answer(_ groups: [ActivityGroup]) -> String {
        let when = period.label(offset)
        let name = title ?? "事项"
        if groups.isEmpty { return "\(when)没有\(name)记录。" }
        if countOnly {
            let total = groups.reduce(Int64(0)) { $0 + ($1.unit == .times ? $1.amount / 100 : Int64($1.count)) }
            return "\(when)\(name)共记录 \(total) 次。"
        }
        let details = groups.prefix(5).map(\.label).joined(separator: "，")
        return "\(when)记录了\(details)。" + (groups.count > 5 ? "更多记录见「今日」的事项统计。" : "")
    }
}

extension DayBook {
    // Aggregate all matching rows in SQLite independently of the visible
    // details page, including records beyond the first 1,000.
    func activities(_ interval: DateInterval, title: String? = nil, unit: ActivityUnit? = nil) throws -> [ActivityGroup] {
        var args: [Field] = [.number(try stamp(interval.start)), .number(try stamp(interval.end))]
        var filter = ""
        if let title {
            filter += " AND substr(category,instr(category,'|')+1)=?"
            args.append(.text(DayActivity.clean(title)))
        }
        if let unit {
            filter += " AND substr(category,1,instr(category,'|')-1)=?"
            args.append(.text(unit.rawValue))
        }
        return try connection().read("""
            SELECT category,count(*),sum(amount) FROM day_entries
            WHERE kind='activity' AND stamp>=? AND stamp<? \(filter)
            GROUP BY category ORDER BY max(stamp) DESC,category LIMIT 201
            """, args) { row in
            let parts = String(cString: sqlite3_column_text(row, 0)).split(separator: "|", maxSplits: 1)
            guard parts.count == 2, let unit = ActivityUnit(rawValue: String(parts[0])) else { throw BookError.corrupt }
            return ActivityGroup(title: String(parts[1]), unit: unit, count: Int(sqlite3_column_int64(row, 1)),
                                 amount: sqlite3_column_int64(row, 2))
        }
    }

    func activityDetails(_ interval: DateInterval, title: String, limit: Int, offset: Int) throws -> [DayActivity] {
        guard !title.isEmpty else { return try list(DayActivity.self, within: interval, limit: limit, offset: offset) }
        guard (1...1000).contains(limit), offset >= 0 else { throw BookError.invalid }
        return try connection().read("""
            SELECT payload,revision,id FROM day_entries WHERE kind='activity' AND stamp>=? AND stamp<?
            AND substr(category,instr(category,'|')+1)=? ORDER BY stamp DESC,id DESC LIMIT ? OFFSET ?
            """, [.number(try stamp(interval.start)), .number(try stamp(interval.end)), .text(title),
                  .number(Int64(limit)), .number(Int64(offset))]) { try decode(DayActivity.self, $0) }
    }

    func activityTrend(_ group: ActivityGroup, ending: Date, calendar: Calendar = BookPeriod.calendar) throws -> [Int64] {
        // Derive each day using the device calendar, including DST changes.
        try (-6...0).map { offset in
            let interval = BookPeriod.day.interval(at: ending, offset: offset, calendar: calendar)
            return try activities(interval, title: group.title, unit: group.unit).first?.amount ?? 0
        }
    }
}
