import SwiftUI

struct StewardView: View {
    @EnvironmentObject private var model: AssistantModel
    @ObservedObject var voice: VoiceController
    @State private var goals: [StewardGoal] = []
    @State private var adding = false
    @State private var loading = false
    @State private var issue: String?

    private var service: GoalService? {
        guard model.isConnected, model.hasMemory, let api = model.api else { return nil }
        return GoalService(api: api)
    }

    var body: some View {
        List {
            if let service {
                if let issue { Text(issue).foregroundStyle(.red) }
                Section {
                    NavigationLink { DreamReportView(api: service.api, voice: voice) } label: {
                        Label("整理报告", systemImage: "moon.stars")
                    }
                    NavigationLink { PersonaView(api: service.api) } label: {
                        Label("风格与成长", systemImage: "person.crop.circle.badge.checkmark")
                    }
                }
                Section {
                    Button { adding = true } label: { Label("新建目标", systemImage: "plus.circle.fill") }
                        .accessibilityIdentifier("newGoal")
                    if goals.isEmpty && !loading {
                        Text("把一个想法拆成几步。你可以逐项勾选，或授权管家在整理时继续研究。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                group("管家建议", goals.filter { $0.state == "proposed" }, service)
                group("正在关注", goals.filter { !$0.finished && $0.state != "proposed" }, service)
                group("已结束", goals.filter(\.finished), service)
            } else {
                Section {
                    Label(model.isConnected ? "当前服务不支持研究目标" : "连接电脑后管理目标", systemImage: "scope")
                        .font(.headline)
                    Text("目标和研究进度保存在配对电脑上。")
                        .foregroundStyle(.secondary).font(.subheadline)
                }
            }
            Section {
                NavigationLink { BriefingSettings() } label: {
                    Label("今日简报", systemImage: "sunrise")
                }.accessibilityIdentifier("briefingSettings")
                NavigationLink { ComputerTasksView(voice: voice) } label: {
                    Label("电脑任务", systemImage: "desktopcomputer")
                }
                .accessibilityIdentifier("computerTasks")
            }
        }
        .navigationTitle("管家")
        .task(id: model.isConnected) { await refresh() }
        .refreshable { await refresh() }
        .sheet(isPresented: $adding, onDismiss: { Task { await refresh() } }) {
            if let service { GoalEditor(service: service, goal: nil) }
        }
    }

    @ViewBuilder private func group(_ title: String, _ items: [StewardGoal], _ service: GoalService) -> some View {
        if !items.isEmpty {
            Section(title) {
                ForEach(items) { item in
                    NavigationLink {
                        GoalDetail(service: service, initial: item, voice: voice)
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(item.title, systemImage: item.symbol).font(.headline).lineLimit(2)
                            HStack {
                                Text(item.status)
                                Spacer()
                                Text("\(item.completed) / \(item.steps.count) 步").monospacedDigit()
                            }.font(.caption).foregroundStyle(.secondary)
                            if !item.finished { ProgressView(value: Double(item.completed), total: Double(max(1, item.steps.count))) }
                        }.padding(.vertical, 4)
                    }
                }
            }
        }
    }

    private func refresh() async {
        guard let service, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            let result = try await service.list()
            guard !Task.isCancelled else { return }
            goals = result
            issue = nil
        } catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }
}

private struct GoalEditor: View {
    @EnvironmentObject private var model: AssistantModel
    let service: GoalService
    let goal: StewardGoal?
    @Environment(\.dismiss) private var dismiss
    @State private var input: GoalInput
    @State private var questions: String
    @State private var saving = false
    @State private var issue: String?

    init(service: GoalService, goal: StewardGoal?) {
        self.service = service
        self.goal = goal
        let draft = GoalInput(goal: goal)
        _input = State(initialValue: draft)
        _questions = State(initialValue: draft.questions.joined(separator: "\n"))
    }

    private var availableMethods: [String] {
        var methods = ["checklist", "outline", "library"]
        if model.supportsLibraryIndex || input.method == StewardGoal.hybridLibrary {
            methods.append(StewardGoal.hybridLibrary)
        }
        return methods + ["web", "codex"]
    }
    private var plan: GoalInput {
        var p = input
        p.questions = questions.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return p
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("想完成什么") {
                    TextField("例如，调研独立开发方向", text: $input.title, axis: .vertical).lineLimit(1...4)
                    TextField("完成条件（可选）", text: $input.criterion, axis: .vertical)
                    Picker("推进方式", selection: $input.method) {
                        ForEach(availableMethods, id: \.self) { key in
                            Text(StewardGoal.methods[key] ?? key).tag(key)
                        }
                    }
                }
                if input.method == StewardGoal.hybridLibrary {
                    Text(model.supportsLibraryIndex ? StewardGoal.hybridNotice : "电脑未启用资料库混合检索。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if ["web", "codex"].contains(input.method) {
                    Section {
                        Text(input.method == "web" ? "联网检索支持关键词。使用维基百科时也可填写对应语言的 HTTPS 条目链接。" : "电脑 Codex 在临时空目录中分析问题，无法查看你的代码和聊天记录。")
                        Text("仅创建目标不会发送内容。授权后会把每个步骤的问题发往外部服务。请逐条检查，避免包含隐私。").foregroundStyle(.secondary)
                    }.font(.footnote)
                }
                Section {
                    TextField("每行写一个步骤", text: $questions, axis: .vertical).lineLimit(4...10)
                } header: { Text("步骤 · 最多 5 个") } footer: {
                    Text("留空时按标题中的句号、问号或分号拆分。按顺序推进，每个问题要能单独理解。请勿填写凭据。")
                }
                Section {
                    Picker("优先级", selection: $input.priority) {
                        Text("低").tag(0)
                        Text("普通").tag(1)
                        Text("高").tag(2)
                    }
                    Stepper("有效期 \(input.days) 天", value: $input.days, in: 1...30)
                } footer: {
                    Text(goal == nil ? "保存只创建计划。自动执行和对外发送需要单独确认。" :
                         "修改计划会撤回自动授权，并清除已更改步骤及其后续的成果。更改目标、条件或推进方式将重置全部进度。")
                }
                if let issue { Text(issue).foregroundStyle(.red) }
            }
            .disabled(saving)
            .navigationTitle(goal == nil ? "新建目标" : "修改计划")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() }.disabled(saving) }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { Task { await save() } }.disabled(saving || !plan.valid)
                }
            }
        }
        .interactiveDismissDisabled(saving)
    }

    private func save() async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do { _ = try await service.save(plan, editing: goal); dismiss() }
        catch { issue = error.localizedDescription }
    }
}

struct GoalDetail: View {
    @EnvironmentObject private var model: AssistantModel
    let service: GoalService
    @ObservedObject var voice: VoiceController
    let quick: Bool
    let initialIssue: String?
    @Environment(\.scenePhase) private var phase
    @AppStorage("pa.bargeWhileReading") private var allowBarge = false
    @State private var readOnSuccess: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var goal: StewardGoal
    @State private var policy: AnalysisPolicy?
    @State private var editing = false
    @State private var operation: String?
    @State private var working = false
    @State private var issue: String?

    init(service: GoalService, initial: StewardGoal, voice: VoiceController, quick: Bool = false,
         automaticRead: Bool = false, initialIssue: String? = nil) {
        self.service = service
        self.voice = voice
        self.quick = quick
        self.initialIssue = initialIssue
        _readOnSuccess = State(initialValue: automaticRead)
        _goal = State(initialValue: initial)
    }
    private var method: String { goal.method }
    private var explanation: String {
        switch operation {
        case "run", "arm": return policy?.notice(for: goal, automatic: operation == "arm") ?? ""
        case "delete": return "删除目标、所有步骤和研究结果。已派发的任务仍可能产生费用。"
        case "cancel": return "停止剩余步骤，保留已完成的结果。此操作无法撤销。"
        case "retry": return "确认已核对上一次的结果和用量。重置为待推进后不会自动重试。"
        default: return ""
        }
    }

    var body: some View {
        List {
            Section {
                Label(goal.title, systemImage: goal.symbol).font(.title3.bold())
                if let text = goal.criterion, !text.isEmpty { Text(text) }
                ProgressView(value: Double(goal.completed), total: Double(max(goal.steps.count, 1)))
                LabeledContent(goal.status, value: "\(goal.completed) / \(goal.steps.count) 步")
                LabeledContent("推进方式", value: goal.methodName)
                LabeledContent("截止时间", value: goal.expires.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("已尝试", value: "\(goal.attempts) / 12 步")
                if let initialIssue { Text(initialIssue).foregroundStyle(.orange) }
                if let reason = goal.reasonText { Text(reason).font(.footnote).foregroundStyle(.orange) }
                if let issue { Text(issue).foregroundStyle(.red) }
            }
            actions
            ForEach(goal.steps) { step in
                Section("第 \(step.number) 步") {
                    Label(step.question, systemImage: step.state == "done" ? "checkmark.circle.fill" : "circle")
                    if step.state == "running" { ProgressView("正在处理") }
                    if step.state == "held" { Text("已搁置，请核对后再推进。").foregroundStyle(.secondary) }
                    if let name = step.model { Text(name).font(.caption).foregroundStyle(.secondary) }
                    if let text = step.result {
                        Text(text).textSelection(.enabled)
                        Button("朗读结果", systemImage: "speaker.wave.2") {
                            readOnSuccess = false
                            voice.speak(text, allowBarge: quick && allowBarge)
                        }.buttonStyle(.borderless)
                    }
                    if let refs = step.sources {
                        ForEach(Array(refs.enumerated()), id: \.offset) { _, ref in
                            if let raw = ref.url, let url = URL(string: raw), url.scheme == "https" {
                                Link(destination: url) {
                                    VStack(alignment: .leading) {
                                        Text(ref.title)
                                        Text(url.host() ?? "").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            } else { Text(ref.title).font(.subheadline) }
                            if let excerpt = ref.excerpt { Text(excerpt).font(.caption).textSelection(.enabled) }
                        }
                    }
                }
            }
            Section {
                if !goal.finished { Button("结束目标", role: .destructive) { operation = "cancel" } }
                Button("删除目标", role: .destructive) { operation = "delete" }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if voice.isSpeaking {
                Button("停止朗读") { voice.stopSpeaking() }.padding().frame(maxWidth: .infinity).background(.bar)
            }
        }
        .onChange(of: goal.state, initial: true) { _, state in
            guard readOnSuccess else { return }
            if state != "running" { readOnSuccess = false }
            if state == "done", phase == .active, let text = goal.steps.last?.result {
                voice.speak(text, allowBarge: quick && allowBarge)
            }
        }
        .onChange(of: phase) { _, next in if next != .active { readOnSuccess = false } }
        .onChange(of: voice.audioInterrupted) { _, _ in readOnSuccess = false }
        .onDisappear { readOnSuccess = false; if voice.isSpeaking { voice.stopSpeaking() } }
        .navigationTitle("目标详情")
        .task(id: goal.steps.last?.result == nil ? nil : goal.version) {
            guard let binding = model.bookBinding, model.isConnected,
                  FootprintHub.shared.prefs.researchBinding == binding, FootprintHub.shared.prefs.researchAdvice else { return }
            try? await FootprintStore.shared.noteViewed(goal, binding: binding, now: Date())
        }
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await load() }
        .task { await load() }
        .task(id: phase == .active && goal.state == "running") {
            while phase == .active && goal.state == "running" && !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                if !working && operation == nil { await load() }
            }
        }
        .disabled(working)
        .sheet(isPresented: $editing, onDismiss: { Task { await load() } }) {
            GoalEditor(service: service, goal: goal)
        }
        .alert("确认操作", isPresented: Binding(get: { operation != nil }, set: { if !$0 { operation = nil } }), presenting: operation) { action in
            Button("确认", role: ["delete","cancel"].contains(action) ? .destructive : nil) { act(action) }
            Button("取消", role: .cancel) {}
        } message: { _ in Text(explanation) }
    }

    @ViewBuilder private var actions: some View {
        if !goal.finished {
            Section {
                if goal.state == "running" {
                    Button("暂停推进", role: .destructive) { act("pause") }
                } else {
                    if !goal.expired {
                        switch goal.state {
                        case "proposed": Button("接受建议，加入目标") { act("accept") }
                        case "paused": Button("恢复为待推进") { act("resume") }
                        case "held": Button("已核对，准备重试") { operation = "retry" }
                        case "ready":
                            if method == "checklist" {
                                Button("完成第 \(goal.completed + 1) 步") { act("check") }
                            } else if let policy {
                                if method == StewardGoal.hybridLibrary && !model.supportsLibraryIndex {
                                    Text("电脑未启用资料库混合检索。").foregroundStyle(.secondary)
                                } else if let problem = policy.researchProblem(for: goal) {
                                    Text(problem).foregroundStyle(.secondary)
                                } else {
                                    Button("现在推进") { operation = "run" }
                                    if !goal.automatic {
                                        if policy.dream_enabled == true {
                                            Button("允许 Dreaming 定时推进") { operation = "arm" }
                                        } else {
                                            Text("要自动执行，请先在设置中开启定时整理。").font(.footnote)
                                        }
                                    }
                                }
                            }
                            if goal.automatic { Button("撤回定时授权") { act("disarm") } }
                            Button("暂停目标") { act("pause") }
                        default: EmptyView()
                        }
                    }
                    Button("修改计划") { editing = true }
                }
            }
        }
    }

    private func load() async {
        guard !working else { return }
        do {
            let current = try await service.detail(goal.id)
            if current.version >= goal.version { goal = current }
            policy = try await service.policy()
            issue = nil
        } catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }
    private func act(_ action: String) {
        guard !working else { return }
        if method == StewardGoal.hybridLibrary && ["run", "arm"].contains(action) && !model.supportsLibraryIndex {
            issue = "电脑未启用资料库混合检索。"
            return
        }
        working = true
        let displayed = goal
        let consent = policy
        Task {
            defer { working = false }
            do {
                if action == "delete" { try await service.delete(displayed); dismiss() }
                else { goal = try await service.perform(action, goal: displayed, policy: consent) }
                issue = nil
            } catch {
                issue = error.localizedDescription
                if let updated = try? await service.detail(displayed.id) { goal = updated }
                policy = try? await service.policy()
            }
        }
    }
}
