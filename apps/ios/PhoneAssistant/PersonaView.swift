import SwiftUI

struct PersonaSettings: Codable, Equatable, Sendable {
    var version: Int
    var enabled, growth, opinions: Bool
    var base: [String: Int]
    var locks: [String: Bool]
    static let axes = ["warmth","detail","independence","initiative"]
    static let labels = ["warmth":"温暖程度","detail":"解释深度","independence":"独立判断","initiative":"主动建议"]
    static let descriptions = [
        "warmth":"从客观克制到更关心感受",
        "detail":"从只给要点到展开依据和步骤",
        "independence":"从陈述事实到主动检查反例、表达分歧",
        "initiative":"从只答当前问题到主动建议下一步"
    ]
    mutating func apply(_ levels: [Int]) {
        for (name, level) in zip(Self.axes, levels) where locks[name] != true { base[name] = level }
    }
}

struct PersonaSnapshot: Decodable, Sendable {
    struct Event: Decodable, Identifiable, Sendable {
        let id, run_id, source_id, kind, state, title, basis: String
        let axis, counter: String?
        let delta: Int?
        let created_ms, updated_ms: Int64
        var status: String {
            ["accepted":"保留中","pending":"待核对","dismissed":"已忽略",
             "reverted":"已撤销","superseded":"已由手动设置替换"][state] ?? state
        }
    }
    let settings: PersonaSettings
    let current: [String: Int]
    let events: [Event]
    let mood: String
    let mood_until_ms: Int64?
    var moodLabel: String {
        ["steady":"平稳","attentive":"体贴","focused":"专注","reflective":"审慎","curious":"好奇"][mood] ?? "平稳"
    }
}

struct PersonaCommand: Identifiable, Encodable, Sendable {
    let version: Int
    let id: String
    let action: String
    var label: String {
        ["accept":"接受这条建议","decline":"忽略这条建议","revert":"撤销这条变更","reset":"清除成长记录并恢复初始设置"][action] ?? action
    }
}

struct PersonaView: View {
    let api: any CompanionTransport
    @State private var profile: PersonaSnapshot?
    @State private var draft: PersonaSettings?
    @State private var busy = false
    @State private var issue: String?
    @State private var command: PersonaCommand?
    @State private var saving = false

    var body: some View {
        Form {
            if let issue {
                Section {
                    Text(issue).foregroundStyle(.red)
                    Button("重新载入") { Task { await load() } }
                }
            }
            if let profile, let values = Binding($draft) {
                let dirty = profile.settings != values.wrappedValue
                Section {
                    Toggle("使用个性化对话风格", isOn: values.enabled)
                        .onChange(of: values.enabled.wrappedValue) { _, enabled in
                            if !enabled { values.growth.wrappedValue = false; values.opinions.wrappedValue = false }
                        }
                    if values.enabled.wrappedValue {
                        LabeledContent("近期表达倾向", value: profile.moodLabel)
                        if let until = profile.mood_until_ms {
                            Text("将在 \(Date(timeIntervalSince1970: Double(until) / 1000).formatted(date: .abbreviated, time: .shortened)) 回到平稳。")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("普通聊天会把表达风格传给所选模型。不会附上反馈原文，也不会改变工具授权或消费上限。临时对话会跳过。")
                }
                if values.enabled.wrappedValue {
                    PersonaSliders(settings: values, current: profile.current)
                    Section {
                        Toggle("根据明确反馈提出风格调整", isOn: values.growth)
                        Toggle("在反思和研究中形成独立观点", isOn: values.opinions)
                    } header: { Text("Dreaming 中的成长") } footer: {
                        Text("每次最多调整一级，接受后生效。忽略后 7 天不再建议调整同一项。观点保存在管家页，包含依据和反例，不写成你的事实。使用生成模型才会提炼观点。")
                    }
                }
                if dirty {
                    Button("保存风格和权限") { saving = true }
                }
                let pending = profile.events.filter { $0.state == "pending" }
                let history = profile.events.filter { $0.state != "pending" }
                if !pending.isEmpty {
                    Section("等待核对") { events(pending, profile: profile, dirty: dirty) }
                }
                if !history.isEmpty {
                    Section("成长记录与已保留观点") { events(history, profile: profile, dirty: dirty) }
                }
                Section {
                    Button("重置人格和成长记录", role: .destructive) {
                        command = PersonaCommand(version: profile.settings.version, id: "", action: "reset")
                    }
                } footer: { Text("删除原始反馈也会移除对应调整。重置会保留你的聊天和记忆。") }
            } else if busy { ProgressView() }
        }
        .disabled(busy).navigationTitle("风格与成长")
        .toolbar {
            if let draft, draft != profile?.settings {
                ToolbarItem(placement: .topBarTrailing) { Button("保存") { saving = true }.disabled(busy) }
            }
        }
        .task { await load() }
        .alert("保存管家风格？", isPresented: $saving) {
            Button("保存") { Task { await save() } }
            Button("取消", role: .cancel) {}
        } message: { Text("手动修改的维度将使用新的初始值，替换此前的动态调整。锁定阻止后续调整。关闭成长会停止产生相应建议。") }
        .confirmationDialog(command?.label ?? "", isPresented: Binding(
            get: { command != nil }, set: { if !$0 { command = nil } }), titleVisibility: .visible, presenting: command) { cmd in
            Button("确认", role: cmd.action == "reset" ? .destructive : nil) { Task { await apply(cmd) } }
        }
    }

    @ViewBuilder private func events(_ events: [PersonaSnapshot.Event], profile: PersonaSnapshot, dirty: Bool) -> some View {
        ForEach(events) { change in
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(change.kind == "opinion" ? "管家观点" : "表达偏好")
                    Spacer()
                    Text(change.status)
                }.font(.caption).foregroundStyle(.secondary)
                Text(change.title).font(.headline)
                Text(change.basis)
                if let counter = change.counter { Text("需要重新考虑的情况 · " + counter).font(.subheadline).foregroundStyle(.secondary) }
                if let axis = change.axis, let delta = change.delta {
                    Text((PersonaSettings.labels[axis] ?? axis) + (delta > 0 ? " +1" : " −1")).monospacedDigit()
                }
                NavigationLink("核对原始资料") { FeedbackEvidence(api: api, event: change) }
                    .font(.footnote)
                HStack {
                    if change.state == "pending" {
                        Button("接受") { set("accept", change) }
                        Button("忽略") { set("decline", change) }
                    } else if change.state == "accepted" && profile.settings.locks[change.axis ?? ""] != true {
                        Button("撤销") { set("revert", change) }
                    }
                }.buttonStyle(.bordered).disabled(dirty)
            }.padding(.vertical, 5)
        }
    }

    private func set(_ action: String, _ change: PersonaSnapshot.Event) {
        if let profile { command = PersonaCommand(version: profile.settings.version, id: change.id, action: action) }
    }
    private func update(_ action: @MainActor () async throws -> PersonaSnapshot) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let value = try await action()
            profile = value
            draft = value.settings
            issue = nil
        } catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }
    private func load() async { await update { try await api.get("v2/persona", as: PersonaSnapshot.self) } }
    private func save() async {
        if let draft { await update { try await api.put("v2/persona", body: draft, as: PersonaSnapshot.self) } }
    }
    private func apply(_ cmd: PersonaCommand) async {
        await update { try await api.post("v2/persona/commands", body: cmd, as: PersonaSnapshot.self) }
    }
}

private struct PersonaSliders: View {
    @Binding var settings: PersonaSettings
    let current: [String: Int]
    var body: some View {
        Section {
            Menu("选择初始风格") {
                Button("温和陪伴") { settings.apply([4,2,2,1]) }
                Button("简明务实") { settings.apply([1,1,3,2]) }
                Button("善于质疑") { settings.apply([2,3,4,3]) }
                Button("平衡") { settings.apply([2,2,3,1]) }
            }
            ForEach(PersonaSettings.axes, id: \.self) { key in
                let locked = settings.locks[key] == true
                VStack(alignment: .leading, spacing: 6) {
                    Stepper(value: Binding(get: { settings.base[key] ?? 2 }, set: { settings.base[key] = $0 }), in: 0...4) {
                        Text("\(PersonaSettings.labels[key] ?? key) · \(settings.base[key] ?? 2)")
                    }.disabled(locked)
                    Text(PersonaSettings.descriptions[key] ?? "").font(.caption).foregroundStyle(.secondary)
                    Toggle("已生效 \(current[key] ?? 2) 级 · 锁定", isOn: Binding(
                        get: { settings.locks[key] ?? false }, set: { settings.locks[key] = $0 })).font(.subheadline)
                }.padding(.vertical, 3)
            }
        } header: { Text("初始值 · 0 至 4 级") }
    }
}

private struct FeedbackEvidence: View {
    let api: any CompanionTransport
    let event: PersonaSnapshot.Event
    @State private var sources: [DreamSource] = []
    @State private var issue: String?
    var body: some View {
        List {
            if let issue { Text(issue).foregroundStyle(.red) }
            ForEach(sources.filter { event.kind == "opinion" || $0.id == event.source_id }) { source in
                Section(source.chat_id == nil ? "整理资料" : "对话提问") {
                    Text(source.text).textSelection(.enabled)
                }
            }
        }
        .navigationTitle("来源")
        .task {
            do { sources = try await api.get("v2/runs/" + event.run_id + "/sources", as: [DreamSource].self) }
            catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
    }
}
