import SwiftUI

struct ChatContextMenu: View {
    @EnvironmentObject private var model: AssistantModel
    private struct MemoryConsent {
        let model: String?
        let focused: Bool
        let generation: Int
    }
    @State private var consent: MemoryConsent?
    private struct RankingConsent {
        let model: String
        let ranker: String
        let generation: Int
    }
    @State private var rankingConsent: RankingConsent?
    @State private var index: IndexTarget?

    private var label: String {
        switch model.nextContext {
        case .regular: return "普通消息"
        case .recall: return "本次带上相关记忆"
        case .focused: return "本次精简检索记忆"
        case .hybrid: return "本次用本地模型筛选记忆"
        case .indexed(let grant):
            if let picks = grant.selection { return "本次仅使用选中的 \(picks.choices.count) 段记忆" }
            return "本次用索引混合检索记忆"
        case .temporary: return "本次只保留聊天记录，不参与整理"
        }
    }

    var body: some View {
        Menu {
            Button("普通消息") { model.nextContext = .regular }
            Button("本次使用已确认记忆") {
                consent = MemoryConsent(model: model.chatModel, focused: false, generation: model.connectionGeneration)
            }
            if let target = model.focusedTarget {
                Button("本次精简检索记忆（实验）") {
                    consent = MemoryConsent(model: target, focused: true, generation: model.connectionGeneration)
                }.accessibilityIdentifier("chooseFocusedMemory")
            }
            if let target = model.indexTarget {
                Button("本次用索引混合检索（实验）") {
                    model.releaseMemoryConsent()
                    index = target
                }.accessibilityIdentifier("chooseIndexedMemory")
            }
            if let name = model.hybridTarget, let recipient = model.chatModel {
                Button("本次重排关键词候选（实验）") {
                    rankingConsent = RankingConsent(model: recipient, ranker: name, generation: model.connectionGeneration)
                }
                    .accessibilityIdentifier("chooseHybridMemory")
            }
            Button("本次跳过上下文和整理，保留聊天记录") { model.nextContext = .temporary }
        } label: {
            Label(label, systemImage: "books.vertical").font(.caption)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityIdentifier("chatContext")
        .sheet(item: $index) { target in
            NavigationStack { MemoryIndexView(generation: target.generation, target: target) }
        }
        .alert("本次重排关键词候选？", isPresented: Binding(
            get: { rankingConsent != nil }, set: { if !$0 { rankingConsent = nil } }
        ), presenting: rankingConsent) { chosen in
            Button("允许一次") {
                if chosen.generation == model.connectionGeneration && chosen.model == model.chatModel &&
                    chosen.ranker == model.hybridTarget { model.nextContext = .hybrid(chosen.ranker) }
            }
            Button("取消", role: .cancel) {}
        } message: { chosen in
            Text("候选较多时，把当前问题和最多 16 条非私密、可分享的摘录交给电脑上的 \(chosen.ranker) 排序。超时改用关键词检索。" +
                 (chosen.model.hasPrefix("ollama/")
                    ? "本地对话模型 \(chosen.model) 最多收到 4 条已确认的相关摘录，可能包含私密或仅本地记忆。"
                    : "云端模型 \(chosen.model) 将收到问题和最多 4 条已确认的相关摘录，排除私密和仅本地记忆。"))
        }
        .alert(consent?.focused == true ? "本次精简检索记忆？" : "本次使用记忆？", isPresented: Binding(
            get: { consent != nil }, set: { if !$0 { consent = nil } }
        ), presenting: consent) { chosen in
            Button("允许一次") {
                guard chosen.generation == model.connectionGeneration, chosen.model == model.chatModel,
                      model.isConnected, model.hasMemory else { return }
                if !chosen.focused { model.nextContext = .recall }
                else if let target = model.focusedTarget, target == chosen.model { model.nextContext = .focused(target) }
            }
            Button("取消", role: .cancel) {}
        } message: { chosen in
            let destination = chosen.model ?? "当前模型"
            let scope = model.isDemo || destination.hasPrefix("ollama/")
                ? "本地对话可能包含私密或仅本地记忆。"
                : "云端对话排除私密和仅本地记忆，按所选模型计费。"
            let method = chosen.focused ? "电脑按关键词、标签和时间筛选，简短追问可参考上一条提问。不调用额外模型，换个说法可能找不到。" : ""
            Text("\(method)\(destination) 最多收到 4 条已确认的记忆摘录。\(scope)")
        }
    }
}

struct DreamScheduleEditor: View {
    @Binding var policy: AnalysisPolicy

    private func component(_ hour: Bool) -> Binding<Int> {
        Binding(get: {
            let value = policy.dream_at ?? "02:00"
            return Int(hour ? value.prefix(2) : value.suffix(2)) ?? 0
        }, set: { newValue in
            let value = policy.dream_at ?? "02:00"
            let part = String(format: "%02d", newValue)
            policy.dream_at = hour ? part + ":" + String(value.suffix(2)) : String(value.prefix(2)) + ":" + part
        })
    }

    var body: some View {
        Section {
            Toggle("定时整理", isOn: Binding(get: { policy.dream_enabled == true }, set: {
                policy.dream_enabled = $0
                if !$0 { policy.collect_chats = false; policy.suggest_goals = false }
            }))
            if policy.dream_enabled == true {
                HStack {
                    Text("北京时间")
                    Spacer()
                    Picker("时", selection: component(true)) {
                        ForEach(0..<24, id: \.self) { Text(String(format: "%02d", $0)).tag($0) }
                    }.labelsHidden()
                    Text(":")
                    Picker("分", selection: component(false)) {
                        ForEach(0..<60, id: \.self) { Text(String(format: "%02d", $0)).tag($0) }
                    }.labelsHidden()
                }
                Toggle("自动收集新对话中的提问", isOn: Binding(
                    get: { policy.collect_chats == true }, set: { policy.collect_chats = $0 }))
                Toggle("从资料中提议待研究的目标", isOn: Binding(
                    get: { policy.suggest_goals == true }, set: { policy.suggest_goals = $0 }))
                if policy.suggest_goals == true {
                    Text("只从成功整理的资料中选择明确意向，每批最多两个。提议会保留来源，需要你接受和授权才会推进。").font(.footnote).foregroundStyle(.secondary)
                }
                if policy.collect_chats == true {
                    Text("仅整理成功对话中你发送的文字。下一条消息可在聊天页选择跳过。关闭收集并保存将清除尚未整理的对话来源。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        } header: { Text("Dreaming") } footer: {
            Text("电脑服务运行时，到点后检查新资料，每类每天最多整理一批。草稿需要你在「记忆」确认。按已保存的类别模型执行并受额度限制。选用云端模型会发送该类别的资料并可能计费。")
        }
    }
}

struct MemoryEntry: Codable, Identifiable, Sendable {
    let id, category, text, state, updated_at: String
    let version: Int
    let run_id: String?
    var local_only: Bool? = nil
    var profile: MemoryProfile? = nil
    var locked: Bool? = nil
    var archived: Bool? = nil
    var claim_key: String? = nil
    var claim_value: String? = nil
    var contested: Bool? = nil
    var duplicate: Bool? = nil
    var confirmed: Bool { state == "confirmed" }
}

struct DreamSource: Decodable, Identifiable, Sendable {
    let id, category, text, state, created_at: String
    let chat_id: String?
    var label: String {
        ["running": "整理中", "held": "已搁置", "queued": "待整理", "processed": "已整理"][state] ?? state
    }
}

private struct FactEdit: Encodable, Sendable {
    let text: String
    let version: Int
    let profile: MemoryProfile
}
private struct DreamNote: Encodable, Sendable { let request_id, category, text: String }

struct MemoryView: View {
    @EnvironmentObject private var model: AssistantModel

    var body: some View {
        Group {
            if !model.isConnected, let items = model.offlineMemory {
                OfflineMemories(entries: items)
            } else if !model.isConnected {
                ContentUnavailableView("记忆保存在电脑上", systemImage: "desktopcomputer",
                    description: Text("连接配对电脑后，可查看、确认和更正记忆。"))
            } else if model.hasMemory, let api = model.api {
                MemoryLibrary(api: api, generation: model.connectionGeneration)
            } else {
                ContentUnavailableView("当前电脑服务不支持记忆", systemImage: "books.vertical")
            }
        }
        .navigationTitle("记忆")
    }
}

private struct OfflineMemories: View {
    @EnvironmentObject private var model: AssistantModel
    let entries: [MemoryEntry]
    @State private var query = ""
    var body: some View {
        List {
            Section {
                Text("离线副本 · 可能不是最新内容，重新连接后同步。").font(.footnote)
                Button("清除离线副本", role: .destructive) {
                    model.keepMemory(nil, generation: model.connectionGeneration)
                }
            }
            ForEach(entries.filter { $0.offlineAllowed && (query.isEmpty || $0.text.localizedCaseInsensitiveContains(query)) }) { item in
                VStack(alignment: .leading, spacing: 6) {
                    Text(item.text).textSelection(.enabled)
                    if item.local_only == true { LocalMemoryLabel() }
                }
            }
        }
        .searchable(text: $query, prompt: "搜索本机已确认记忆")
    }
}

private struct LocalMemoryLabel: View {
    var body: some View {
        Label("仅本地模型", systemImage: "lock.shield").font(.caption).foregroundStyle(.secondary)
    }
}

private struct MemoryLibrary: View {
    @EnvironmentObject private var model: AssistantModel
    let api: any CompanionTransport
    let generation: Int
    @State private var entries: [MemoryEntry] = []
    @State private var sources: [DreamSource] = []
    @State private var query = ""
    @State private var busy = false
    @State private var issue: String?
    @State private var add = false
    @State private var selected: MemoryEntry?
    @State private var removal: DreamSource?

    private var visible: [MemoryEntry] {
        query.isEmpty ? entries : entries.filter { $0.text.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        List {
            if let issue {
                Section {
                    Text(issue).foregroundStyle(.red)
                    Button("重新载入") { Task { await load() } }
                }
            }
            Section {
                Button { add = true } label: { Label("记住一件事或安排整理", systemImage: "plus.circle.fill") }
                NavigationLink {
                    MemorySearchLibrary(api: api, generation: generation)
                } label: {
                    Label("全部记忆、冲突与归档", systemImage: "rectangle.stack.badge.magnifyingglass")
                }
                if model.supportsMemoryIndex {
                    NavigationLink {
                        MemoryIndexView(generation: generation, target: nil)
                    } label: {
                        Label("电脑上的记忆索引", systemImage: "text.magnifyingglass")
                    }.accessibilityIdentifier("manageMemoryIndex")
                }
                if entries.isEmpty && sources.isEmpty && !busy && issue == nil {
                    Text("可以直接保存偏好，也可以把笔记、反馈和问题放入 Dreaming 队列。")
                        .foregroundStyle(.secondary)
                }
            } footer: {
                Text("在「设置」开启定时整理并分配次数。只有确认过的内容，才会在允许使用记忆时参与回答。")
            }
            Toggle("在手机离线保留最多 50 条已确认记忆", isOn: Binding(
                get: { model.offlineMemory != nil },
                set: { enabled in
                    model.keepMemory(enabled ? entries : nil, generation: generation)
                    if enabled { model.refreshOfflineMemory() }
                }))
            if model.offlineMemory != nil {
                Text("在聊天里输入「查记忆 咖啡」或「查聊天 地铁」即可在本机查找。置顶和重要记忆优先，副本可能有延迟。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            group("待确认", visible.filter { !$0.confirmed })
            group("已记住", visible.filter { $0.available }.sorted { ($0.profile?.pinned ?? false) && !($1.profile?.pinned ?? false) })
            group("暂停使用", visible.filter { $0.confirmed && !$0.available })
            if !sources.isEmpty && query.isEmpty {
                Section("整理队列") {
                    ForEach(sources) { source in
                        VStack(alignment: .leading, spacing: 6) {
                            Text((AnalysisPolicy.names[source.category] ?? source.category) + " · " + source.label)
                                .font(.caption).foregroundStyle(.secondary)
                            Text(source.text).lineLimit(4)
                            HStack {
                                if source.state == "held" {
                                    Button("重新排队") { Task { await change(source, "retry") } }
                                }
                                Button("移除", role: .destructive) { removal = source }
                            }.buttonStyle(.borderless)
                        }
                    }
                }
            }
        }
        .searchable(text: $query, prompt: "查找最近 100 条记忆")
        .overlay { if busy { ProgressView() } }
        .disabled(busy)
        .task { await load() }
        .refreshable { await load() }
        .sheet(isPresented: $add, onDismiss: { Task { await load() } }) {
            MemoryEditor(api: api, entry: nil)
        }
        .sheet(item: $selected, onDismiss: { Task { await load() } }) { item in
            MemoryEditor(api: api, entry: item) {
                if model.offlineMemory != nil { model.keepMemory([], generation: generation) }
            }
        }
        .alert("从整理队列移除？", isPresented: Binding(get: { removal != nil }, set: { if !$0 { removal = nil } }),
               presenting: removal) { item in
            Button("移除", role: .destructive) { Task { await change(item, "delete") } }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("会停止本批正在进行的整理，原聊天记录保留。") }
    }

    @ViewBuilder private func group(_ name: String, _ items: [MemoryEntry]) -> some View {
        if !items.isEmpty {
            Section(name) {
                ForEach(items) { entry in
                    Button { selected = entry } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(entry.text).lineLimit(4).foregroundStyle(.primary)
                            if entry.local_only == true { LocalMemoryLabel() }
                            if !entry.badges.isEmpty {
                                Text(entry.badges.joined(separator: " · ")).foregroundStyle(entry.contested == true ? Color.orange : .secondary).font(.caption)
                            }
                            Text((entry.run_id == nil ? "手动保存" : AnalysisPolicy.names[entry.category] ?? entry.category)
                                + " · " + String(entry.updated_at.prefix(10)))
                                .font(.caption).foregroundStyle(.secondary)
                        }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }
    }

    private func change(_ source: DreamSource, _ action: String) async {
        guard !busy else { return }
        busy = true
        do {
            _ = try await api.post("v2/dreams/sources/" + source.id + "/commands", body: ["action": action], as: Acceptance.self)
        } catch { busy = false; issue = error.localizedDescription; return }
        busy = false
        await load()
    }

    private func load() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let records = try await api.get("v2/memories", as: [MemoryEntry].self)
            let queue = try await api.get("v2/dreams/sources", as: [DreamSource].self)
            entries = records
            if model.offlineMemory != nil && model.isConnected && !Task.isCancelled {
                if generation == model.connectionGeneration { model.refreshOfflineMemory() }
            }
            sources = queue
            issue = nil
        } catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }
}

private struct MemorySearchLibrary: View {
    let api: any CompanionTransport
    let generation: Int
    @EnvironmentObject private var model: AssistantModel
    @State private var chosen: MemoryEntry?
    @State private var refreshID = UUID()

    var body: some View {
        MemoryBrowser(api: api) { chosen = $0 }
            .id(refreshID)
            .sheet(item: $chosen, onDismiss: { refreshID = UUID(); model.refreshOfflineMemory() }) { item in
                MemoryEditor(api: api, entry: item) {
                    if model.offlineMemory != nil { model.keepMemory([], generation: generation) }
                }
            }
    }
}

struct MemoryEditor: View {
    let api: any CompanionTransport
    let entry: MemoryEntry?
    let willChange: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var mode = "save"
    @State private var profile: MemoryProfile
    @State private var requestID = UUID().uuidString
    @State private var busy = false
    @State private var issue: String?
    @State private var delete = false
    @State private var sources: [DreamSource] = []

    init(api: any CompanionTransport, entry: MemoryEntry?, willChange: @escaping () -> Void = {}) {
        self.willChange = willChange
        self.api = api
        self.entry = entry
        _text = State(initialValue: entry?.text ?? "")
        _profile = State(initialValue: entry?.profile ?? MemoryProfile())
    }

    var body: some View {
        NavigationStack {
            Form {
                if entry == nil {
                    Picker("保存方式", selection: $mode) {
                        Text("直接记住").tag("save")
                        ForEach(AnalysisPolicy.categories, id: \.self) { key in
                            Text("安排" + (AnalysisPolicy.names[key] ?? key)).tag(key)
                        }
                    }
                }
                Section {
                    TextField("输入偏好、笔记或问题", text: $text, axis: .vertical).lineLimit(5...15).disabled(entry?.locked == true)
                } footer: {
                    if entry?.local_only == true {
                        Text("这条记忆来自电脑资料库。确认或修改后，仍然只有本地模型可以使用。")
                    } else {
                        Text(mode == "save" ? "保存后成为可检索的已确认记忆。请勿填写密码或密钥。" : "加入队列后按设置中的模型执行。如果选用 GPT、Gemini 或 DeepSeek，排队内容会发送到相应云端。")
                    }
                }
                if let entry, entry.profile != nil {
                    MemoryManagement(api: api, entry: entry, invalidate: willChange) { dismiss() }
                }
                if mode == "save" && entry?.locked != true {
                    MemoryProfileFields(profile: $profile, localOnly: entry?.local_only == true)
                }
                if !sources.isEmpty {
                    Section("草稿来源") {
                        ForEach(sources) { source in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(source.chat_id == nil ? "提交的资料" : "聊天提问").font(.caption).foregroundStyle(.secondary)
                                Text(source.text).textSelection(.enabled)
                            }
                        }
                    }
                }
                if text.utf8.count > 8000 {
                    Text("内容过长，请缩短到 8,000 字节以内。").foregroundStyle(.red)
                }
                if let issue { Text(issue).foregroundStyle(.red) }
                if entry != nil && entry?.locked != true {
                    Button("删除这条记录", role: .destructive) { delete = true }
                }
            }
            .navigationTitle(entry == nil ? "添加记忆" : entry?.confirmed == true ? "更正记忆" : "审核草稿")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if entry?.locked != true {
                        Button(mode == "save" ? "确认保存" : "加入队列") { Task { await submit(false) } }
                            .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                      text.utf8.count > 8000 || (mode == "save" && !profile.valid))
                    }
                }
            }
            .onChange(of: text) { _, _ in requestID = UUID().uuidString }
            .onChange(of: mode) { _, _ in requestID = UUID().uuidString }
            .task {
                guard let id = entry?.run_id else { return }
                do { sources = try await api.get("v2/runs/" + id + "/sources", as: [DreamSource].self) }
                catch { issue = error.localizedDescription }
            }
            .alert("删除记忆和关联的整理资料？", isPresented: $delete) {
                Button("删除", role: .destructive) { Task { await submit(true) } }
                Button("取消", role: .cancel) {}
            } message: { Text("删除后不再参与检索。原聊天和已经发送的内容不会被删除。") }
        }
        .disabled(busy)
        .interactiveDismissDisabled(busy)
    }

    private func submit(_ removing: Bool) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            if let entry {
                willChange()
                let path = "v2/memories/" + entry.id
                if removing {
                    _ = try await api.post(path + "/commands", body: ["action": "delete"], as: Acceptance.self)
                } else {
                    _ = try await api.put(path, body: FactEdit(text: text, version: entry.version, profile: profile), as: MemoryEntry.self)
                }
            } else if mode == "save" {
                _ = try await api.post("v2/memories", body: FactEdit(text: text, version: 0, profile: profile), as: MemoryEntry.self)
            } else {
                let note = DreamNote(request_id: requestID, category: mode, text: text)
                _ = try await api.post("v2/dreams/sources", body: note, as: DreamSource.self)
            }
            dismiss()
        } catch { issue = error.localizedDescription }
    }
}
