import SwiftUI

struct AgendaReviewView: View {
    let review: AgendaReview
    @EnvironmentObject private var day: DayModel
    @EnvironmentObject private var model: AssistantModel
    @EnvironmentObject private var agenda: AgendaModel
    @Environment(\.dismiss) private var dismiss
    @State private var selected: AgendaOption?
    @State private var notice: String?
    @State private var submitting = false

    private var action: AgendaChange.Operation { review.change.operation }
    private func description(_ option: AgendaOption) -> String {
        let original = option.matched.formatted(date: .abbreviated, time: .shortened)
        if case .shift = action { return original + " → " + nextDate(option.value) }
        if case .reschedule = action { return original + " → " + nextDate(option.value) }
        return original
    }
    private func nextDate(_ value: AgendaItem) -> String {
        value.date.formatted(date: .abbreviated, time: .shortened)
    }

    var body: some View {
        NavigationStack {
            List {
                if let notice { Text(notice).foregroundStyle(.red) }
                Section {
                    ForEach(review.options) { option in
                        Button { selected = option } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                Label(option.original.title, systemImage: option.original.channel.symbol)
                                    .font(.headline).foregroundStyle(.primary)
                                Text(description(option)).font(.subheadline).monospacedDigit()
                                if option.original.rule != .once {
                                    Text("\(option.original.recurrence) · 本次会修改整组重复提醒。").font(.footnote).foregroundStyle(.orange)
                                }
                                if option.original.paused && action != .resume {
                                    Text("已暂停，改期不会自动开启。").font(.footnote).foregroundStyle(.secondary)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityIdentifier("agendaChangeOption")
                    }
                } header: { Text("请选择一项，共 \(review.options.count) 项匹配") } footer: {
                    Text("只修改你确认的那一项。「取消」会暂停提醒并保留记录。「删除」会同时移除行程。")
                }
            }
            .disabled(submitting || agenda.busy)
            .navigationTitle(action.label).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("返回") { dismiss() }.disabled(submitting) }
            }
            .interactiveDismissDisabled(submitting)
            .alert(action.label + "？", isPresented: Binding(get: { selected != nil }, set: { if !$0 { selected = nil } }), presenting: selected) { option in
                Button("确认" + (action == .delete ? "删除" : "变更"), role: action == .delete ? .destructive : nil) { apply(option) }
                Button("返回", role: .cancel) {}
            } message: { option in
                Text("「\(option.original.displayTitle)」\n" + description(option) +
                     (option.original.rule == .once ? "" : "\n会影响整组重复提醒，包括后续日期。"))
            }
        }
    }
    private func apply(_ option: AgendaOption) {
        guard !submitting && !agenda.busy else { return }
        submitting = true
        Task {
            defer { submitting = false }
            do {
                let after = review.change.candidates([option.original], now: Date()).first
                guard after?.value == option.value, after?.matched == option.matched else {
                    throw ClientError.message("匹配时间已经改变，请返回重新核对。")
                }
                let result: String
                if action == .delete {
                    await agenda.remove(option.original)
                    if let issue = agenda.issue { throw ClientError.message(issue) }
                    result = "已删除"
                } else {
                    let state = try await agenda.save(option.value)
                    result = state.text
                }
                if model.draft == review.original { model.draft = "" }
                let next = option.value.next(after: Date())
                let when = next != nil && action != .delete ? "，下次时间 " + (next?.formatted(date: .abbreviated, time: .shortened) ?? "") : ""
                day.show(DayReply("「\(option.original.displayTitle)」\(result)\(when)。", allowAutomaticRead: !option.original.hideDetail))
                dismiss()
            } catch { notice = error.localizedDescription }
        }
    }
}
