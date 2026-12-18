import Foundation

enum ReceiptProblem: LocalizedError, Equatable {
    case notExpense, ambiguous, unreadable, tooLarge
    var errorDescription: String? {
        switch self {
        case .notExpense: "这张截图可能是退款、收入、其他币种或未完成的交易，没有记账。"
        case .ambiguous: "识别到多个可能的实付金额。请选择单笔付款详情，或手动记账。"
        case .unreadable: "没有识别出明确的人民币实付金额。请选择清晰的支付成功截图，或手动记账。"
        case .tooLarge: "图片过大。请裁剪后再选择，文件应小于 20 MB。"
        }
    }
}

struct ReceiptReading: Sendable {
    let expense: Expense
    let hasDate: Bool
    let hasTitle: Bool
    var notice: String {
        var hints = ["已在本机识别图片，保存前请核对实付金额。"]
        if !hasDate { hints.append("未确定支付时间，已暂用当前时间。") }
        if !hasTitle { hints.append("可补充商家或用途。") }
        return hints.joined()
    }
}

enum ReceiptParser {
    private static let positive = ["实际付款金额","实际支付金额","实际支付","实际付款","实付金额","实付款","支付金额","付款金额","实付","实扣","扣款金额"]
    private static let completed = ["支付成功","付款成功","已支付","交易成功","扣款成功","支付完成","付款完成","支付时间","付款时间"]
    private static let exclude = ["订单金额","原价","立减","补贴","优惠","折扣","服务费","零钱余额","账户余额","红包抵扣","已省","节省","返现","积分","应付","代金券"]
    private static let invalid = ["已退款","退款成功","已全额退","已退回","退款金额","退款中","退款到账","收款成功","收款到账","已收款","已到账","收入","支付失败","付款失败","支付中","待付款","交易关闭","交易取消","退款详情","付款失败","等待付款","待收款","已退还","交易失败","美元","美金","港币","港元","日元","欧元","USD","HKD","EUR","JPY","US$","$","€","£"]
    private static let titleLabels = ["商户全称", "商户名称", "商家名称", "商家简称", "收款方", "商品说明", "商品名称", "收款商家", "商户", "商家"]
    private static let separators = CharacterSet(charactersIn: ":： ").union(.whitespacesAndNewlines)

    static func read(_ observations: [String], now: Date = Date(), calendar: Calendar = BookPeriod.calendar) throws -> ReceiptReading {
        let rows = observations.prefix(120).map {
            String($0.prefix(220)).folding(options: .widthInsensitive, locale: Locale(identifier: "zh_CN"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
        let compact = rows.map { $0.filter { !$0.isWhitespace } }
        let all = compact.joined(separator: "\n").uppercased()
        guard !invalid.contains(where: { all.contains($0) }) else { throw ReceiptProblem.notExpense }
        let paid = completed.contains(where: { all.contains($0) })
        var byLabel = Set<Int64>()
        var byContext = Set<Int64>()
        for (i, raw) in compact.enumerated() {
            let previous = i > 0 ? compact[i-1].trimmingCharacters(in: separators) : ""
            if exclude.contains(where: { raw.contains($0) }) { continue }
            let label = positive.first(where: { raw.hasPrefix($0) })
            let success = completed.first(where: { raw.hasPrefix($0) })
            let direct = label != nil || positive.contains(previous)
            if !direct && exclude.contains(previous) { continue }
            var line = String(raw.dropFirst((label ?? success ?? "").count)).trimmingCharacters(in: separators)
            if line.isEmpty { continue }
            if line.hasPrefix("+") { throw ReceiptProblem.notExpense }
            let negative = ["-", "−", "–"].contains(String(line.prefix(1)))
            if negative { line.removeFirst() }
            let currency = line.hasPrefix("¥") || line.hasPrefix("CNY") || line.hasPrefix("人民币") || line.hasSuffix("元")
            for prefix in ["¥", "人民币", "CNY"] where line.hasPrefix(prefix) { line.removeFirst(prefix.count) }
            if line.hasSuffix("元") { line.removeLast() }
            guard direct || (paid && (currency || negative || completed.contains(previous))) else { continue }
            guard line.range(of: #"^(?:[0-9]{1,8}|[0-9]{1,3}(?:,[0-9]{3}){1,2})(?:\.[0-9]{1,2})?$"#, options: .regularExpression) != nil,
                  let fen = Yuan.parse(line.replacingOccurrences(of: ",", with: "")), fen > 0 else { continue }
            if direct { byLabel.insert(fen) }
            else { byContext.insert(fen) }
        }
        let candidates = byLabel.isEmpty ? byContext : byLabel
        guard let fen = candidates.first else { throw ReceiptProblem.unreadable }
        guard candidates.count == 1 else { throw ReceiptProblem.ambiguous }
        let title = merchant(in: rows)
        let date = timestamp(in: rows, calendar: calendar, now: now)
        let name = title ?? "扫码支付"
        return ReceiptReading(expense: Expense(date: date ?? now, title: name, fen: fen, kind: ExpenseKind.infer(name)),
                              hasDate: date != nil, hasTitle: title != nil)
    }

    private static func merchant(in rows: [String]) -> String? {
        for label in titleLabels {
            for (index, raw) in rows.enumerated() where raw.hasPrefix(label) {
                var name = String(raw.dropFirst(label.count)).trimmingCharacters(in: separators)
                if name.isEmpty && index+1 < rows.count { name = rows[index+1] }
                let blocked = ["订单", "单号", "编号", "账号", "银行", "支付", "交易", "电话", "付款", "优惠", "详情", "余额", "¥", "*"]
                guard (2...44).contains(name.count), name.contains(where: \.isLetter),
                      !blocked.contains(where: { name.contains($0) }),
                      name.range(of: #"[0-9]{5,}"#, options: .regularExpression) == nil else { continue }
                return name
            }
        }
        return nil
    }

    private static func timestamp(in rows: [String], calendar: Calendar, now: Date) -> Date? {
        let pattern = #"(20[0-9]{2})[-年./]([0-9]{1,2})[-月./]([0-9]{1,2})日?\s+([0-9]{1,2}):([0-9]{2})(?::([0-9]{2}))?(?![0-9])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let dates = rows.indices.compactMap { i -> Date? in
            let raw = rows[i]
            let context = (i > 0 ? rows[i-1] : "") + raw
            guard ["支付时间", "交易时间", "付款时间", "扣款时间"].contains(where: { context.contains($0) }) else { return nil }
            guard let hit = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) else { return nil }
            func value(_ index: Int) -> Int {
                if let range = Range(hit.range(at: index), in: raw) { return Int(raw[range]) ?? -1 }
                return 0
            }
            let c = DateComponents(year: value(1), month: value(2), day: value(3), hour: value(4), minute: value(5), second: value(6))
            guard c.isValidDate(in: calendar), let date = calendar.date(from: c),
                  date <= now.addingTimeInterval(300) else { return nil }
            return date
        }
        return Set(dates).count == 1 ? dates.first : nil
    }
}
