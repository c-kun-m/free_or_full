import SwiftUI

struct AgendaSection: View {
    @EnvironmentObject private var day: DayModel
    @EnvironmentObject private var agenda: AgendaModel

    var body: some View {
        Section {
            if let message = agenda.issue { Text(message).foregroundStyle(.orange).font(.footnote) }
            if agenda.entries.isEmpty {
                Button { day.agendaDraft = AgendaDraft(item: AgendaItem()) } label: {
                    Label("添加行程或闹钟", systemImage: "alarm")
                }.accessibilityIdentifier("addAgenda")
            } else {
                let soon = agenda.entries.filter { $0.next(after: Date()) != nil }
                if soon.isEmpty { Text("当前没有待办行程").font(.subheadline).foregroundStyle(.secondary) }
                ForEach(soon.prefix(3)) { entry in AgendaRow(item: entry) }
                NavigationLink(value: TodayDestination.agenda) {
                    HStack {
                        Text("全部行程")
                        Spacer()
                        Text("\(agenda.entries.count)").foregroundStyle(.secondary)
                    }
                }.accessibilityIdentifier("allAgenda")
            }
        } header: {
            HStack {
                Text("接下来")
                Spacer()
                Button { day.agendaDraft = AgendaDraft(item: AgendaItem()) } label: {
                    Label("新建", systemImage: "plus")
                }.textCase(nil).accessibilityIdentifier("newAgenda")
            }
        }
    }
}

struct AgendaList: View {
    @EnvironmentObject private var agenda: AgendaModel
    @EnvironmentObject private var day: DayModel
    @State private var keyword = ""
    @State private var selection = 0

    private var items: [AgendaItem] {
        agenda.entries.filter { item in
            (keyword.isEmpty || item.title.localizedCaseInsensitiveContains(keyword)) &&
            (selection == 0 || (selection == 1 && item.next(after: Date()) != nil) ||
             (selection == 2 && item.next(after: Date()) == nil))
        }
    }

    var body: some View {
        List {
            Picker("行程状态", selection: $selection) {
                Text("全部").tag(0)
                Text("待办").tag(1)
                Text("已过或暂停").tag(2)
            }.pickerStyle(.segmented)
            if let issue = agenda.issue { Text(issue).foregroundStyle(.orange) }
            if items.isEmpty {
                ContentUnavailableView("没有匹配的行程", systemImage: "calendar.badge.checkmark")
            }
            ForEach(items) { item in AgendaRow(item: item) }
        }.navigationTitle("全部行程")
        .searchable(text: $keyword, prompt: "查找事项")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { day.agendaDraft = AgendaDraft(item: AgendaItem()) } label: { Label("添加行程", systemImage: "plus") }
            }
        }
        .refreshable { await agenda.refresh() }
    }
}

private struct AgendaRow: View {
    let item: AgendaItem
    @EnvironmentObject private var day: DayModel
    @EnvironmentObject private var agenda: AgendaModel
    @State private var deleting = false

    var body: some View {
        let status = agenda.statuses[item.id] ?? .unavailable
        let next = item.next(after: Date()) ?? item.date
        Button { day.agendaDraft = AgendaDraft(item: item) } label: {
            HStack(spacing: 12) {
                Image(systemName: item.finished ? "checkmark.circle.fill" : item.channel.symbol)
                    .font(.title3).foregroundStyle(status.warning ? Color.orange : .teal)
                    .frame(width: 39, height: 39).background(.teal.opacity(0.1), in: Circle())
                VStack(alignment: .leading, spacing: 5) {
                    Text(item.title).lineLimit(2).strikethrough(item.finished)
                    Text(next.formatted(date: .abbreviated, time: .shortened))
                        .font(.subheadline.weight(.medium)).monospacedDigit()
                    Text("\(item.recurrence) · \(item.spoken ? "语音" : item.channel.rawValue) · \(status.text)")
                        .foregroundStyle(status.warning ? Color.orange : .secondary)
                        .font(.caption).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 2)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
        .accessibilityIdentifier("agendaRow")
        .disabled(agenda.busy)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("删除", role: .destructive) { deleting = true }
            if !item.finished && (item.rule != .once || item.date > Date()) {
                Button(item.paused ? "恢复" : "暂停") {
                    var changed = item
                    changed.paused.toggle()
                    Task { await agenda.change(changed) }
                }.tint(.indigo)
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if item.rule == .once && !item.finished {
                Button("完成") {
                    var done = item
                    done.finished = true
                    Task { await agenda.change(done) }
                }.tint(.green)
            }
        }
        .confirmationDialog("同时移除已安排的提醒", isPresented: $deleting, titleVisibility: .visible) {
            Button("删除行程", role: .destructive) { Task { await agenda.remove(item) } }
        }
    }
}

struct AgendaEditor: View {
    let draft: AgendaDraft
    @State private var item: AgendaItem
    @State private var issue: String?
    @State private var deleting = false
    @EnvironmentObject private var model: AssistantModel
    @EnvironmentObject private var day: DayModel
    @EnvironmentObject private var agenda: AgendaModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    init(draft: AgendaDraft) {
        self.draft = draft
        _item = State(initialValue: draft.item)
    }

    private var editing: Bool { draft.item.revision > 0 }
    private var allowed: Bool { AlertChannel.supported.contains(item.channel) }
    private var maySave: Bool {
        item.valid && !agenda.busy && (!item.active || item.channel == .list ||
            (allowed && item.next(after: Date()) != nil))
    }
    private var timeBinding: Binding<Date> {
        Binding(get: {
            if item.rule == .once { return item.date }
            return item.next(after: Date()) ?? item.date
        }, set: { item.setTime($0) })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("到点要做什么", text: $item.title, axis: .vertical)
                        .lineLimit(1...3).accessibilityIdentifier("agendaTitle")
                    Picker("提醒方式", selection: $item.channel) {
                        ForEach(AlertChannel.allCases) { channel in
                            Label(channel.rawValue, systemImage: channel.symbol).tag(channel)
                        }
                    }.accessibilityIdentifier("agendaChannel")
                    .onChange(of: item.channel) { _, mode in
                        if mode == .list { item.spoken = false; item.hideDetail = false }
                    }
                    if !allowed { Text("系统闹钟需要 iOS 26。请改为本地通知或只记行程。").foregroundStyle(.orange) }
                    if item.title.count > 120 { Text("内容最多 120 字。").foregroundStyle(.red) }
                } footer: {
                    if item.channel == .notification { Text("通知声音和显示受系统权限、静音与专注模式影响。") }
                    if item.channel == .alarm { Text("确认后才申请系统闹钟权限。停止后不会追问或反复催促。") }
                }

                Section {
                    Picker("重复", selection: $item.rule) {
                        ForEach(RepeatRule.allCases) { rule in Text(rule.rawValue).tag(rule) }
                    }.onChange(of: item.rule) { _, mode in
                        if mode != .once { item.finished = false }
                    }
                    if item.rule == .weekly {
                        Picker("星期", selection: Binding(get: { item.weekday }, set: { selected in
                            let cal = BookPeriod.calendar
                            let delta = selected - cal.component(.weekday, from: item.date)
                            if let date = cal.date(byAdding: .day, value: delta, to: item.date) { item.setTime(date) }
                        })) {
                            ForEach([2,3,4,5,6,7,1], id: \.self) { n in
                                Text(["周日","周一","周二","周三","周四","周五","周六"][n - 1]).tag(n)
                            }
                        }
                    }
                    DatePicker("时间", selection: timeBinding,
                        displayedComponents: item.rule == .once ? [.date, .hourAndMinute] : [.hourAndMinute])
                    if item.active, let next = item.next(after: Date()) {
                        LabeledContent(item.rule == .once ? "行程时间" : "下次时间",
                            value: next.formatted(date: .abbreviated, time: .shortened))
                    } else if item.active && item.channel != .list {
                        Text("这个时间已过，请选择未来的时间。").foregroundStyle(.red)
                    }
                    if editing {
                        if !item.finished { Toggle("暂停", isOn: $item.paused) }
                        if item.rule == .once { Toggle("已完成", isOn: $item.finished) }
                    }
                } footer: {
                    if item.rule == .workdays { Text("按当地周一至周五重复，未排除节假日。") }
                    else if item.rule != .once { Text("跟随当地时间重复。") }
                }

                if item.channel != .list {
                    Section {
                        Toggle("隐藏提醒中的事项详情", isOn: $item.hideDetail)
                            .accessibilityIdentifier("hideAgendaDetails")
                            .onChange(of: item.hideDetail) { _, hidden in if hidden { item.spoken = false } }
                        Toggle("到点朗读事项", isOn: $item.spoken).disabled(item.hideDetail)
                            .accessibilityIdentifier("speakAgenda")
                        if item.spoken && item.title.count > 48 { Text("朗读最多 48 字，请缩短内容。").foregroundStyle(.red) }
                    } footer: {
                        Text("朗读会预先在手机上生成语音文件，锁屏时周围的人也可能听到内容。会在删除、暂停或替换提醒时移除音频。")
                    }
                }
                if let status = agenda.statuses[item.id], status.warning {
                    Section {
                        Text(status.text).foregroundStyle(.orange)
                        Button("打开系统设置") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                    } footer: { Text("授权后再次保存，可重新申请安排。") }
                }
                if let issue { Text(issue).foregroundStyle(.red) }
                if editing {
                    Button("删除行程", role: .destructive) { deleting = true }
                }
            }.disabled(agenda.busy)
            .scrollDismissesKeyboard(.interactively)
            .interactiveDismissDisabled(agenda.busy)
            .navigationTitle(editing ? "编辑行程" : "核对行程").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(agenda.busy) }
                ToolbarItem(placement: .confirmationAction) {
                    if agenda.busy { ProgressView() }
                    else { Button("保存") { Task { await save() } }.disabled(!maySave).accessibilityIdentifier("saveAgenda") }
                }
            }
            .confirmationDialog("删除后同时移除已安排的提醒", isPresented: $deleting, titleVisibility: .visible) {
                Button("确认删除", role: .destructive) {
                    Task {
                        await agenda.remove(draft.item)
                        if let error = agenda.issue { issue = error } else { dismiss() }
                    }
                }
            }
        }
    }

    private func save() async {
        do {
            let state = try await agenda.save(item)
            if let original = draft.original {
                let when = item.next(after: Date())?.formatted(date: .abbreviated, time: .shortened) ?? ""
                day.reply = DayReply("「\(item.displayTitle)」\(when)，\(state.text)。", allowAutomaticRead: !item.hideDetail)
                if model.draft == original { model.draft = "" }
            }
            dismiss()
        } catch { issue = error.localizedDescription }
    }
}
