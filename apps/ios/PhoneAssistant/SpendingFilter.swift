import Foundation

/// "Unmarked" includes old entries. It must never mean "other" or "all".
enum ChannelSelection: Hashable, Identifiable, Sendable {
    case all
    case only(PaymentChannel)
    case unmarked

    static var choices: [Self] { [.all] + PaymentChannel.allCases.map(Self.only) + [.unmarked] }
    var id: Self { self }

    var label: String {
        switch self {
        case .all: "全部渠道"
        case .only(let channel): channel.label
        case .unmarked: "渠道未标注"
        }
    }

    var icon: String {
        switch self {
        case .all: "line.3.horizontal.decrease.circle"
        case .only(let channel): channel.icon
        case .unmarked: "questionmark.circle"
        }
    }

    var spoken: String {
        switch self {
        case .all: ""
        case .only(.wechat): "微信"
        case .only: label
        case .unmarked: "未标注渠道的"
        }
    }

    func includes(_ channel: PaymentChannel?) -> Bool {
        switch self {
        case .all: true
        case .only(let target): channel == target
        case .unmarked: channel == nil
        }
    }
}

struct SpendingFilter: Equatable, Hashable, Sendable {
    var channel: ChannelSelection = .all
    var category: ExpenseKind?

    var label: String { channel.spoken + (category?.rawValue ?? "") }
    var unmarked: Self { .init(channel: .unmarked, category: category) }
}

/// A review screen is pinned to the date boundaries the user actually saw.
/// Inbox items have no confirmed category. Never discard them based on one.
struct PaymentWindow: Hashable, Sendable {
    let interval: DateInterval
    let channel: ChannelSelection
    let through: Date

    var dateLabel: String {
        let style = Date.FormatStyle().year().month().day().locale(Locale(identifier: "zh_CN"))
        let start = interval.start.formatted(style)
        let end = min(through, interval.end.addingTimeInterval(-1))
        let finish = end.formatted(style)
        let dates = finish == start ? start : start + " 至 " + finish
        if through >= interval.end { return dates }
        return dates + " · 截至 " + end.formatted(.dateTime.hour().minute().locale(Locale(identifier: "zh_CN")))
    }

    func includes(_ item: PaymentItem) -> Bool {
        item.date >= interval.start && item.date < interval.end && item.date <= through &&
            channel.includes(item.channel)
    }
}

extension PaymentItem {
    var channel: PaymentChannel? { match.isWeChat ? .wechat : nil }
}

extension PaymentInbox {
    func within(_ window: PaymentWindow?) -> PaymentInbox {
        guard let window else { return self }
        return PaymentInbox(stats: stats, items: items.filter(window.includes))
    }
}

/// Only counts and the separately marked, unallocated refund figure may
/// leave the inbox for an answer. Never add these values to confirmed spend.
struct ReviewCounts: Equatable, Sendable {
    private(set) var debits = 0
    private(set) var duplicates = 0
    private(set) var refunds = 0
    private(set) var refundFen: Int64 = 0

    var count: Int { debits + refunds }

    mutating func add(_ item: PaymentItem) {
        switch item.match.direction {
        case .debit:
            debits += 1
            if item.possibleDuplicate { duplicates += 1 }
        case .refund:
            refunds += 1
            // The inbox is capped at 300 entries, each at most Yuan.maximum.
            refundFen += item.match.fen
        }
    }

    func description(channel: ChannelSelection) -> String {
        var parts = [String]()
        if debits > 0 {
            parts.append("\(debits) 条\(channel.spoken)扣款待核对" + (duplicates > 0 ? "，其中 \(duplicates) 条疑似重复" : ""))
        }
        if refunds > 0 { parts.append("\(refunds) 条\(channel.spoken)退款线索待核对，未抵扣") }
        return parts.joined(separator: "，")
    }
}

struct SpendingCoverage: Equatable, Sendable {
    var unmarked = 0
    var review = ReviewCounts()
    var unmarkedReview = ReviewCounts()

    init() {}

    init(filter: SpendingFilter, interval: DateInterval, through date: Date,
         inbox: PaymentInbox, unmarked: Int) {
        self.unmarked = unmarked
        for item in inbox.items where item.date >= interval.start && item.date < interval.end && item.date <= date {
            if filter.channel.includes(item.channel) {
                review.add(item)
            } else if item.channel == nil {
                unmarkedReview.add(item)
            }
        }
    }

    func notes(for filter: SpendingFilter) -> String {
        var parts = [String]()
        if review.count > 0 {
            parts.append(review.description(channel: filter.channel))
        }
        if unmarkedReview.count > 0 {
            parts.append("\(unmarkedReview.count) 条线索渠道不明")
        }
        if let category = filter.category, !parts.isEmpty {
            let pending = "同周期未分类线索中有 " + parts.joined(separator: "，") + "。"
            return pending + (unmarked > 0 ? "另有 \(unmarked) 笔\(category.rawValue)支出未标注渠道。" : "")
        }
        if unmarked > 0 { parts.append("\(unmarked) 笔\(filter.category?.rawValue ?? "")支出未标注渠道") }
        guard !parts.isEmpty else { return "" }
        return "另有 " + parts.joined(separator: "，") + "。"
    }
}
