import SwiftUI

struct PreferredChatButton: View {
    @EnvironmentObject private var model: AssistantModel
    @State private var connection: Int?

    var body: some View {
        Button("使用 DeepSeek Flash") { connection = model.connectionGeneration }
            .accessibilityIdentifier("chooseDeepSeek")
            .disabled(model.pending != nil || model.sending || model.isPairing)
            .alert("使用 DeepSeek Flash？", isPresented: Binding(
                get: { connection != nil }, set: { if !$0 { connection = nil } }
            ), presenting: connection) { generation in
                Button("允许并切换") {
                    guard model.isConnected, model.connectionGeneration == generation,
                          model.recommendedModel == AssistantModel.flash else { return }
                    model.chooseChatModel(AssistantModel.flash)
                }
                Button("取消", role: .cancel) {}
            } message: { _ in
                Text("发送消息时，电脑会将文字与本次对话中最近最多 6 轮上下文交给 DeepSeek，按 API 用量计费。图片、记忆和后台分析需另外授权。")
            }
    }
}

struct ModelSettingsView: View {
    @EnvironmentObject private var model: AssistantModel

    var body: some View {
        Group {
            if !model.isPaired {
                ContentUnavailableView("尚未配对电脑", systemImage: "desktopcomputer",
                    description: Text("请先从聊天页配对电脑，再选择对话模型和后台用量。"))
            } else if !model.isConnected {
                ContentUnavailableView {
                    Label("电脑暂未连接", systemImage: "wifi.slash")
                } description: {
                    Text("请确认电脑服务正在运行。")
                } actions: {
                    Button("重新连接") { Task { await model.reconnect() } }
                }
            } else if let models = model.chatModels, let api = model.api {
                ConnectedSettings(api: api, models: models, demo: model.isDemo)
            } else {
                ContentUnavailableView("当前服务不支持模型设置", systemImage: "slider.horizontal.3",
                    description: Text("请配对新版 Go 服务。当前连接仍可继续使用原有功能。"))
            }
        }
        .navigationTitle("模型与用量")
    }
}

private struct ConnectedSettings: View {
    @EnvironmentObject private var model: AssistantModel
    @StateObject private var settings: AnalysisSettings
    @State private var confirmReload = false
    @State private var confirmSave = false
    @State private var proposedModel: String?
    let models: [String]
    let demo: Bool

    init(api: any CompanionTransport, models: [String], demo: Bool) {
        self.models = models
        self.demo = demo
        _settings = StateObject(wrappedValue: AnalysisSettings(api: api, demo: demo))
    }

    var body: some View {
        Form {
            chat
            if !demo && (!model.visionModels.isEmpty || model.embeddingModel != nil || !model.indexedModels.isEmpty) {
                modelExperiments
            }
            if let issue = settings.issue {
                Section {
                    Text(issue).foregroundStyle(.red)
                    Button("重新载入") { reload() }
                }
            }
            if settings.available == false {
                Section("后台分析") {
                    Text("此电脑未启用本地模型。为避免产生意外费用，付费 API 仅用于你主动发送的对话。")
                }
            } else if let saved = settings.saved, let draft = Binding($settings.draft) {
                usage(saved)
                analysis
                PolicyEditor(draft: draft, host: settings.host, price: settings.price, usd: settings.usd, choose: settings.select)
                Section {
                    if let problem = settings.validation {
                        Text(problem).foregroundStyle(.red)
                    }
                    Button(settings.dirty ? "保存后台设置" : "后台设置已保存") { confirmSave = true }
                        .disabled(!settings.dirty || settings.validation != nil)
                    if settings.dirty {
                        Button("撤销修改", role: .cancel) { settings.draft = saved }
                    }
                }
            } else if settings.busy {
                ProgressView("正在读取电脑设置…")
            }
        }
        .disabled(settings.busy)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("刷新", systemImage: "arrow.clockwise") { reload() }.disabled(settings.busy)
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil) }
            }
        }
        .task { if !settings.dirty { await settings.load() } }
        .task(id: settings.latest?.id) { await settings.monitor() }
        .alert("重新载入电脑设置？", isPresented: $confirmReload) {
            Button("放弃修改并载入", role: .destructive) { Task { await settings.load() } }
            Button("取消", role: .cancel) {}
        } message: { Text("未保存的后台设置将被覆盖。") }
        .alert("保存后台设置？", isPresented: $confirmSave) {
            Button("保存") { Task { await settings.save() } }
            Button("取消", role: .cancel) {}
        } message: { Text(settings.draft?.confirmation ?? "新设置立即生效。") }
        .alert("使用云端 API 对话？", isPresented: Binding(get: { proposedModel != nil }, set: { if !$0 { proposedModel = nil } }),
               presenting: proposedModel) { name in
            Button("允许并切换") { model.chooseChatModel(name) }
            Button("取消", role: .cancel) {}
        } message: { name in
            Text("电脑会向 " + name + " 发送你主动提交的文字和同一模型在本次会话中最近至多 6 轮记录。API 可能单独收费。")
        }
    }

    private var modelExperiments: some View {
        Section {
            if !model.visionModels.isEmpty {
                Label("看图提问", systemImage: "photo")
                if model.visionTarget == AssistantModel.flash {
                    Text("每次发送前会单独确认是否将图片和问题交给 DeepSeek Flash。").font(.footnote)
                } else if model.visionTarget != nil {
                    Text("从聊天页选一张图。点发送才会交给电脑，首次加载可能较慢。")
                        .font(.footnote)
                } else {
                    Text("请选择标有「可看图」的对话模型。").font(.footnote)
                }
            }
            if !model.indexedModels.isEmpty {
                Label("记忆索引 · 关键词与语义", systemImage: "text.magnifyingglass")
                Text(model.indexTarget == nil ? "请选择支持索引检索的对话模型。" : "可在「记忆」管理电脑上的索引。在聊天页点「普通消息」允许下一条消息使用。")
                    .font(.footnote)
            }
            if let name = model.embeddingModel {
                LabeledContent("记忆重排", value: name)
                Text(model.hybridTarget == nil ? "请选择支持记忆重排的模型。" : "只对关键词候选排序。在聊天页点「普通消息」单次授权。选择 DeepSeek 时，允许分享的摘录会发送到云端。")
                    .font(.footnote)
            }
        } header: {
            Text("实验功能")
        } footer: {
            Text("由配对电脑分别开启。关闭这些功能仍可进行普通文字对话。")
        }
    }

    private func reload() {
        if settings.dirty { confirmReload = true }
        else { Task { await settings.load() } }
    }

    private var chat: some View {
        Section {
            Label(demo ? "离线模拟" : "已配对电脑", systemImage: demo ? "testtube.2" : "desktopcomputer")
            if model.recommendedModel != nil && model.chatModel != AssistantModel.flash {
                PreferredChatButton()
            }
            Menu {
                ForEach(models, id: \.self) { name in
                    Button {
                        if demo || name.hasPrefix("ollama/") { model.chooseChatModel(name) }
                        else { proposedModel = name }
                    } label: {
                        let title = displayName(name) + (model.visionModels.contains(name) ? " · 可看图" : "")
                        if name == model.chatModel { Label(title, systemImage: "checkmark") }
                        else { Text(title) }
                    }
                }
                if !demo && model.chatModel != nil {
                    Button("停用对话模型", role: .destructive) { model.chooseChatModel(nil) }
                }
            } label: {
                HStack {
                    Text("当前模型")
                    Spacer()
                    Text(model.chatModel.map(displayName) ?? "请选择").multilineTextAlignment(.trailing)
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
            }
            .disabled(model.pending != nil || model.sending)
            .accessibilityIdentifier("chatModel")
        } header: {
            Text("对话与语音")
        } footer: {
            if model.pending != nil { Text("请先处理聊天页待发送的消息。") }
            else { Text(demo ? "使用模拟回复，不消耗真实额度。" : "切换后从新对话开始，后台分析模型保持不变。电脑配置的模型会在发送时验证。") }
        }
    }

    private func displayName(_ name: String) -> String {
        if name == AssistantModel.flash { return "DeepSeek Flash · 日常对话" }
        if name == AssistantModel.pro { return "DeepSeek V4 Pro · 推理" }
        return name
    }

    private func usage(_ saved: AnalysisPolicy) -> some View {
        Section {
            HStack {
                Label(!saved.enabled ? "未开启" : saved.paused ? "已暂停" : "已开启",
                      systemImage: !saved.enabled || saved.paused ? "pause.circle" : "checkmark.circle.fill")
                    .foregroundStyle(saved.enabled && !saved.paused ? Color.green : Color.secondary)
                Spacer()
                if saved.enabled {
                    Button(saved.paused ? "恢复分析" : "立即暂停") { Task { await settings.pauseOrResume() } }
                        .buttonStyle(.bordered)
                }
            }
            if saved.dream_enabled == true {
                LabeledContent("Dreaming · 北京时间", value: saved.dream_at ?? "02:00")
            }
            if let counts = settings.usage {
                BudgetUsage(usage: counts, policy: saved)
                meter("今日", used: counts.today, limit: saved.daily)
                meter("本周", used: counts.week, limit: saved.weekly)
                LabeledContent("占用时长", value: "\(Int(ceil(Double(counts.used_or_reserved_ms) / 1000))) / \(saved.daily_seconds) 秒")
                if counts.held_today + counts.unknown_today > 0 {
                    Text("已含预留 \(counts.held_today) 次，待核对 \(counts.unknown_today) 次。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Text("按北京时间重置，每日及每周下次重置分别为 \(String(counts.day_resets.prefix(10))) 和 \(String(counts.week_resets.prefix(10))) 零点。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } header: { Text("后台用量 · 当前生效") }
    }

    private func meter(_ label: String, used: Int, limit: Int) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(label)
                Spacer()
                Text("\(used) / \(limit) 次 · 剩余 \(max(0, limit - used))").font(.subheadline).monospacedDigit()
            }
            ProgressView(value: Double(min(used, limit)), total: Double(max(1, limit)))
        }
    }

    private var analysis: some View {
        Section {
            Picker("类型", selection: $settings.category) {
                ForEach(AnalysisPolicy.categories, id: \.self) { name in Text(AnalysisPolicy.names[name] ?? name).tag(name) }
            }
            if !demo {
                TextField("输入要整理的笔记或问题", text: $settings.note, axis: .vertical).lineLimit(3...8)
                if settings.note.utf8.count > 16000 { Text("内容过长，请缩短到 16,000 字节以内。").foregroundStyle(.red) }
            }
            if let run = settings.latest {
                VStack(alignment: .leading, spacing: 6) {
                    Text((run.scheduled == true ? "Dreaming · " : "") + run.label).font(.headline)
                    if run.scheduled == true && run.status == "succeeded" {
                        Text("请到「记忆」查看待确认草稿。").font(.caption)
                    }
                    Text((AnalysisPolicy.names[run.category] ?? run.category) + " · " + run.model).font(.caption).foregroundStyle(.secondary)
                    if let output = run.output { Text(output).textSelection(.enabled) }
                }
                if run.active {
                    Button("停止当前分析", role: .destructive) { Task { await settings.stop() } }
                }
            }
            if let target = settings.saved?.routes[settings.category]?.model, AnalysisPolicy.isCloud(target) {
                Label("将发送到 \(target) 并计入后台额度", systemImage: "cloud").foregroundStyle(.orange)
            }
            Button(demo ? "模拟一次分析" : "按当前配置分析一次") { Task { await settings.start() } }
                .disabled(!settings.canRun)
        } header: { Text(demo ? "限额演示" : "单次分析") } footer: {
            Text(demo ? "先在下方选择预设并保存。每次用模拟数据测试一次请求。" : "按已保存的类别和模型处理，云端类别可能产生费用。笔记和结果保存在电脑上。")
        }
    }
}

private struct PolicyEditor: View {
    @Binding var draft: AnalysisPolicy
    let host: HostBudget?
    let price: FlashPrice?
    let usd: DollarSheet?
    let choose: (String) -> Void

    var body: some View {
        Section {
            Menu("套用预设") {
                Button("关闭") { choose("off") }
                Button("轻量 · 每天 4 次") { choose("light") }
                Button("标准 · 每天 12 次") { choose("standard") }
                Button("深入 · 每天 30 次") { choose("deep") }
                Button("每天 2 次 · 仅记忆整理") {
                    choose("light")
                    draft.daily = 2
                    draft.routes["memory"]?.limit = 2
                    draft.routes["reflection"]?.limit = 0
                }
            }
            Toggle("允许后台分析", isOn: $draft.enabled)
                .onChange(of: draft.enabled) { _, enabled in
                    if !enabled && draft.dream_at != nil {
                        draft.dream_enabled = false
                        draft.collect_chats = false
                        if draft.suggest_goals != nil { draft.suggest_goals = false }
                        draft.disableCloud()
                        draft.disableExternalTools()
                        if draft.library_daily != nil { draft.library_daily = 0 }
                    }
                }
            if draft.enabled {
                number("每日请求", $draft.daily)
                number("每周请求", $draft.weekly)
                number("每项任务请求", $draft.per_run)
                number("每日时长（秒）", $draft.daily_seconds)
                number("单次时长（秒）", $draft.run_seconds)
            }
        } header: { Text("编辑后台设置") } footer: { Text("修改预设和上限后，请在底部保存。暂停不会重置用量。") }
        if draft.enabled {
            if draft.dream_at != nil { DreamScheduleEditor(policy: $draft) }
            BackgroundBudget(draft: $draft, host: host, price: price, usd: usd)
                .onChange(of: draft.chatDestination) { _, _ in draft.cloud_chats = nil }
            ForEach(AnalysisPolicy.categories, id: \.self) { key in
                if let current = draft.routes[key] {
                    let route = Binding(get: { draft.routes[key] ?? current }, set: { draft.routes[key] = $0 })
                    Section(AnalysisPolicy.names[key] ?? key) {
                        Picker("分析模型", selection: route.model) {
                            ForEach(draft.visibleModels, id: \.self) { name in
                                Text(name == "builtin/extractive" ? "本地文本摘录" : name).tag(name)
                            }
                        }
                        number("每日请求（0 为关闭）", route.limit)
                    }
                }
            }
            Section("各模型每日上限") {
                ForEach(draft.visibleModels, id: \.self) { key in
                    number(key, Binding(get: { draft.model_limits[key] ?? 0 }, set: { draft.model_limits[key] = $0 }))
                }
            }
        }
    }

    private func number(_ name: String, _ value: Binding<Int>) -> some View {
        HStack {
            Text(name)
            Spacer()
            TextField(name, value: value, format: .number.grouping(.never))
                .keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 90)
                .foregroundStyle(Color.accentColor).monospacedDigit()
        }
    }
}
