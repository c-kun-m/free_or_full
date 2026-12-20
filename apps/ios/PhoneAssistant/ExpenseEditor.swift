import SwiftUI

private struct EditableExpense: Identifiable {
    var base: Expense
    var amount: String
    var categoryChanged: Bool
    var id: UUID { base.id }
    var entry: Expense {
        var result = base
        result.title = result.title.trimmingCharacters(in: .whitespacesAndNewlines)
        result.fen = Yuan.parse(amount) ?? 0
        return result
    }
    init(_ expense: Expense) {
        base = expense
        categoryChanged = expense.revision > 0 || expense.kind != .other
        amount = expense.fen > 0 ? Yuan.text(expense.fen) : ""
    }
}

struct ExpenseEditor: View {
    let draft: ExpenseDraft
    @EnvironmentObject private var day: DayModel
    @EnvironmentObject private var model: AssistantModel
    @Environment(\.dismiss) private var dismiss
    @State private var items: [EditableExpense]
    @State private var issue: String?
    @State private var history = [Expense]()
    @State private var confirmDelete = false
    @State private var overlap: PaymentOverlap?

    init(draft: ExpenseDraft) {
        self.draft = draft
        _items = State(initialValue: draft.entries.map(EditableExpense.init))
    }

    private var entries: [Expense] { items.map(\.entry) }
    private var title: String {
        if draft.editing { return "编辑支出" }
        return draft.original != nil || draft.receiptNotice != nil || items.count > 1 ? "核对支出" : "记一笔"
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("\(items.count) 笔合计", value: Yuan.display(entries.reduce(0) { $0 + $1.fen }))
                        .font(.headline).monospacedDigit()
                    if let prior = draft.prior {
                        LabeledContent("原金额", value: Yuan.display(prior.fen))
                    }
                    if let warning = draft.receiptNotice {
                        Label(warning, systemImage: draft.paymentReview == nil ? "doc.text.viewfinder" : "tray")
                            .font(.subheadline).foregroundStyle(.orange)
                            .accessibilityIdentifier("receiptNotice")
                    }
                    if let issue { Text(issue).foregroundStyle(.red) }
                } footer: {
                    Text("请核对金额、时间和渠道。支付渠道可留空，不随账本同步。开启同步后，用途栏的文字会发给电脑。")
                }
                ForEach($items) { $item in
                    Section {
                        ExpenseFields(item: $item)
                        if items.count > 1 {
                            Button(draft.paymentReview == nil ? "移除此笔" : "本次先跳过") {
                                items.removeAll { $0.id == item.id }
                            }
                        }
                    }
                }
                if !draft.editing && draft.paymentReview == nil && items.count < 10 {
                    Button("再记一笔", systemImage: "plus.circle") { items.append(EditableExpense(Expense())) }
                } else if draft.editing {
                    if !history.isEmpty {
                        DisclosureGroup("查看更正历史") {
                            ForEach(history, id: \.revision) { old in
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("第 \(old.revision) 版 · \(old.title) · \(Yuan.display(old.fen))").font(.headline)
                                    Text("\(old.kind.rawValue) · \(old.channelLabel) · \(old.date.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.subheadline).foregroundStyle(.secondary)
                                    Button("填回这版内容") {
                                        guard let current = draft.entries.first else { return }
                                        var copy = old
                                        copy.revision = current.revision
                                        items = [EditableExpense(copy)]
                                    }
                                }
                            }
                            Text("显示最近 20 次更正。填回后需要点保存。").font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Button("删除这笔支出", role: .destructive) { confirmDelete = true }
                }
            }
            .task {
                guard draft.editing, let first = draft.entries.first else { return }
                do { history = try await day.book.history(for: first.id) }
                catch { issue = error.localizedDescription }
            }
            .scrollDismissesKeyboard(.interactively)
            .disabled(day.saving)
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(day.saving)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.disabled(day.saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { Task { await save() } }
                        .disabled(day.saving || entries.isEmpty || !entries.allSatisfy(\.valid))
                        .accessibilityIdentifier("saveExpenses")
                }
            }
            .alert("更正后可能重复", isPresented: Binding(
                get: { overlap != nil },
                set: { if !$0 { overlap = nil } }
            ), presenting: overlap) { warning in
                Button("返回核对", role: .cancel) {}
                Button("确认是不同消费并保存") {
                    Task { await save(accepting: warning) }
                }
            } message: { warning in
                Text(warning.message)
            }
            .confirmationDialog("删除这笔支出和更正历史？此操作无法恢复。", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("确认删除", role: .destructive) {
                    guard let entry = draft.entries.first else { return }
                    Task {
                        await day.remove(entry)
                        if let error = day.issue { issue = error } else { dismiss() }
                    }
                }
            }
        }
    }

    private func save(accepting confirmation: PaymentOverlap? = nil) async {
        issue = nil
        var reviewed = draft
        reviewed.paymentReview?.confirmedEdits = confirmation
        do {
            try await day.save(entries, from: reviewed)
            if let original = draft.original, model.draft == original { model.draft = "" }
            dismiss()
        } catch let warning as PaymentOverlap {
            overlap = warning
        } catch { issue = error.localizedDescription }
    }
}

private struct ExpenseFields: View {
    @Binding var item: EditableExpense

    var body: some View {
        HStack {
            Text("¥").font(.title2).foregroundStyle(.secondary)
            TextField("0.00", text: $item.amount)
                .font(.title2.monospacedDigit().weight(.semibold)).keyboardType(.decimalPad)
                .accessibilityIdentifier("expenseAmount")
        }
        if !item.amount.isEmpty && item.entry.fen == 0 {
            Text("请输入大于零的人民币金额，最多两位小数。").font(.caption).foregroundStyle(.red)
        }
        TextField("用途，例如午饭", text: $item.base.title)
            .accessibilityIdentifier("expenseTitle")
            .onChange(of: item.base.title) { _, text in
                if !item.categoryChanged { item.base.kind = ExpenseKind.infer(text) }
            }
        Picker("分类", selection: Binding(get: { item.base.kind }, set: { kind in
            item.categoryChanged = true
            item.base.kind = kind
        })) {
            ForEach(ExpenseKind.allCases) { kind in Label(kind.rawValue, systemImage: kind.icon).tag(kind) }
        }
        Picker("支付渠道", selection: $item.base.channel) {
            Text("未标注").tag(nil as PaymentChannel?)
            ForEach(PaymentChannel.allCases) { channel in
                Label(channel.label, systemImage: channel.icon).tag(Optional(channel))
            }
        }
        .accessibilityIdentifier("expenseChannel")
        .accessibilityValue(item.base.channelLabel)
        .accessibilityHint("微信绑定银行卡付款仍选微信支付。不能确定时可留空。")
        DatePicker("时间", selection: $item.base.date, in: ...Date(), displayedComponents: [.date, .hourAndMinute])
    }
}
