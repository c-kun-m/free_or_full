import SwiftUI

struct ActivityEditor: View {
    let draft: ActivityDraft
    @EnvironmentObject private var day: DayModel
    @EnvironmentObject private var model: AssistantModel
    @Environment(\.dismiss) private var dismiss
    @State private var item: DayActivity
    @State private var amount: String
    @State private var deleting = false
    @State private var saving = false
    @State private var issue: String?

    init(draft: ActivityDraft) {
        self.draft = draft
        _item = State(initialValue: draft.item)
        _amount = State(initialValue: ActivityUnit.number(draft.item.amount))
    }
    private var entry: DayActivity {
        var clean = item
        clean.title = DayActivity.clean(item.title)
        clean.amount = ActivityUnit.quantity(amount) ?? 0
        clean.note = item.note.trimmingCharacters(in: .whitespacesAndNewlines)
        return clean
    }
    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("事项名称，例如阅读", text: $item.title).accessibilityIdentifier("activityTitle")
                    HStack {
                        TextField("数量", text: $amount).keyboardType(.decimalPad)
                            .accessibilityIdentifier("activityAmount")
                        Picker("单位", selection: $item.unit) {
                            ForEach(ActivityUnit.allCases) { value in Text(value.rawValue).tag(value) }
                        }.labelsHidden().accessibilityLabel("单位")
                    }
                    DatePicker("时间", selection: $item.date, in: ...Date())
                    TextField("可选备注", text: $item.note, axis: .vertical).lineLimit(1...4)
                    if !item.unit.fractional && entry.amount % 100 != 0 {
                        Text("此单位只接受整数。").foregroundStyle(.orange)
                    }
                    if let issue { Text(issue).foregroundStyle(.red) }
                } footer: {
                    Text("仅保存在本机。不同单位分别统计。名称最多 32 字，备注最多 300 字。")
                }
                if item.revision > 0 {
                    Button("删除事项记录", role: .destructive) { deleting = true }.accessibilityIdentifier("removeActivity")
                } else {
                    Section("快捷填写") {
                        ForEach([DayActivity(title: "阅读", unit: .minutes, amount: 3000),
                                 DayActivity(title: "跑步", unit: .kilometers, amount: 300),
                                 DayActivity(title: "喝水", unit: .milliliters, amount: 25000),
                                 DayActivity(title: "打卡")], id: \.title) { preset in
                            Button {
                                item.title = preset.title
                                item.unit = preset.unit
                                amount = ActivityUnit.number(preset.amount)
                            } label: {
                                Label(preset.title + " · " + preset.unit.display(preset.amount), systemImage: preset.unit.icon)
                            }.accessibilityIdentifier("preset-" + preset.title)
                        }
                    }
                }
            }
            .navigationTitle(item.revision == 0 ? "核对事项" : "编辑事项")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { submit(deleting: false) }
                        .disabled(!entry.valid || entry.date > Date()).accessibilityIdentifier("saveActivity")
                }
            }
            .disabled(saving)
            .interactiveDismissDisabled(saving)
            .confirmationDialog("删除这条事项记录？", isPresented: $deleting) {
                Button("确认删除", role: .destructive) { submit(deleting: true) }
            }
        }
    }

    private func submit(deleting: Bool) {
        guard !saving else { return }
        saving = true
        let value = entry
        Task {
            defer { saving = false }
            do {
                if deleting { try await day.book.remove(draft.item) }
                else { try await day.book.save([value]) }
                day.activityRevision = UUID()
                if let origin = draft.original {
                    if model.draft == origin { model.draft = "" }
                    day.show(DayReply("已在手机记录\(value.title) \(value.unit.display(value.amount))。"))
                } else { day.show(nil) }
                dismiss()
            } catch { issue = error.localizedDescription }
        }
    }
}
