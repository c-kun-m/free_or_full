import SwiftUI

struct ExpenseCorrection: Equatable, Sendable {
    let titles: [String]
    let offset: Int
    let fen: Int64
    static func parse(_ s: String) -> LocalCommand? {
        let text = s.folding(options: .widthInsensitive, locale: Locale(identifier: "zh_CN"))
            .trimmingCharacters(in: CharacterSet(charactersIn: "。！!？?")).filter { !$0.isWhitespace }
        guard let separator = ["金额改成", "金额改为", "修改为", "更正为", "改成", "改为"].first(where: text.contains),
              let pivot = text.range(of: separator) else { return nil }
        var item = String(text[..<pivot.lowerBound])
        let amount = String(text[pivot.upperBound...])
        let money = ExpenseKind.infer(item) != .other || ["元", "块", "¥", "账", "支出", "那笔", "上笔", "一笔"].contains(where: text.contains)
        guard money && !["闹钟", "提醒", "行程", "会议"].contains(where: item.contains) else { return nil }
        let hint = LocalCommand.clarify("请说清支出名称和新金额，例如「把昨天午餐改成 28 元」。账本没有变动。")
        guard let fen = Yuan.parse(amount) else { return hint }
        for lead in ["帮我", "请", "把", "将"] where item.hasPrefix(lead) { item.removeFirst(lead.count) }
        var offset = 0
        for (word, delta) in [("今天", 0), ("昨日", -1), ("昨天", -1), ("前天", -2)] where item.hasPrefix(word) {
            item.removeFirst(word.count)
            if item.hasPrefix("的") { item.removeFirst() }
            offset = delta
            break
        }
        for tail in ["的金额", "金额", "这笔支出", "支出", "那笔", "这笔", "的"] where item.hasSuffix(tail) {
            item.removeLast(tail.count)
            break
        }
        guard item.count <= 48 else { return hint }
        if ["上一笔", "上笔", "最后一笔", "刚才", "刚刚", "最近一笔"].contains(item) {
            return .correct(.init(titles: [], offset: offset, fen: fen))
        }
        guard !item.isEmpty else { return hint }
        let aliases = [["午饭","午餐","中饭"],["晚饭","晚餐"],["早餐","早饭","早点"]]
        return .correct(.init(titles: aliases.first { $0.contains(item) } ?? [item], offset: offset, fen: fen))
    }
}

struct ExpenseAlternatives: Identifiable {
    let id = UUID()
    let matches: [Expense]
    let amount: Int64
    let original: String
    func edit(_ chosen: Expense) -> ExpenseDraft {
        var proposal = chosen
        proposal.fen = amount
        return .init(entries: [proposal], original: original, prior: chosen)
    }
}

struct ExpenseChoice: View {
    let alternatives: ExpenseAlternatives
    @Environment(\.dismiss) private var dismiss
    @State private var draft: ExpenseDraft?
    var body: some View {
        if let draft { ExpenseEditor(draft: draft) }
        else {
            NavigationStack {
                List {
                    Section {
                        ForEach(alternatives.matches) { row in
                            Button {
                                draft = alternatives.edit(row)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(row.title).foregroundStyle(.primary).font(.headline)
                                        Text(row.date, style: .time).font(.footnote).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Text(Yuan.display(row.fen)).monospacedDigit()
                                }
                            }.accessibilityIdentifier("correctionCandidate")
                        }
                    } header: {
                        Text("选择要改成 \(Yuan.display(alternatives.amount)) 的一笔")
                    } footer: { Text("最多列出最近 20 笔。选择后还需保存，其他记录不会被修改。") }
                }.navigationTitle("你指哪一笔？").navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
            }
        }
    }
}
