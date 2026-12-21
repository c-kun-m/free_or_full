import SwiftUI

struct ContentView: View {
    @EnvironmentObject private var model: AssistantModel
    @EnvironmentObject private var footprints: FootprintHub
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var voice = VoiceController()
    @StateObject private var day = DayModel()
    @StateObject private var mirror = BookCoordinator()
    @StateObject private var agenda = AgendaModel()
    @AppStorage("pa.readReplies") private var readReplies = false
    @AppStorage("pa.bargeWhileReading") private var bargeWhileReading = false
    @AppStorage("pa.deviceOnlyVoice") private var deviceOnlyVoice = true
    @AppStorage("pa.wakeLocalQueries") private var wakeLocalQueries = false
    @AppStorage("pa.wakeSavedTrails") private var wakeSavedTrails = false
    @State private var tab = 0
    @FocusState private var typingMessage: Bool
    @State private var dictationPrefix = ""
    @State private var showPairing = false
    @State private var photoTarget: PhotoDestination?
    @State private var showSpendingReport = false
    @State private var todayPath: [TodayDestination] = []
    @State private var pendingLedger: (BookPeriod, Int, SpendingFilter)?
    @State private var ledgerList = UUID()
    @State private var delegated: ResearchPrompt?
    @State private var advice: Advice?
    @State private var researchResult: StewardGoal?

    private var conversations: [ChatTurnRecord] {
        var seen = Set<String>()
        return model.chats.filter { seen.insert($0.conversation_id).inserted }
    }

    @State private var briefing: MorningBrief?

    // The row grows once the first text and any retrieval label arrive.
    // Further streaming updates should leave the reader's position alone.
    private var replyAnchor: String? {
        guard let last = model.visibleChats.last else { return nil }
        return (last.output.isEmpty ? "waiting-" : "reply-") + last.id
    }

    private var chatFeed: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    BriefingCard(card: $briefing, tab: $tab)
                    if !model.isPaired {
                        WelcomeSection { showPairing = true }
                    } else {
                        Section {
                            Label(model.connection, systemImage: "desktopcomputer")
                            if let issue = model.connectionIssue {
                                Text(issue).font(.caption).foregroundStyle(.secondary)
                                Button("重新连接") { Task { await model.reconnect() } }
                            }
                            if model.isConnected && !model.agentConfigured && model.recommendedModel != nil {
                                PreferredChatButton()
                            } else if model.isConnected && !model.agentConfigured {
                                Text(model.chatModels == nil ? "电脑尚未启用助手模型，请在电脑上配置模型后重启服务。" : "请先在「设置」里选择对话模型。")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else if let name = model.chatModel {
                                Label(model.isDemo ? "离线模拟 · " + name : name, systemImage: "cpu")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if model.isConnected && model.agentConfigured && model.visibleChats.isEmpty {
                        Section {
                            Text("有什么可以帮你？").font(.title3)
                            Text(model.chatModels == nil ? "可以询问以前的记录，也可以让电脑里的 Codex 处理项目。" : "输入文字，或点击麦克风说话。你可以随时打断回答。")
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(model.visibleChats) { turn in
                        Section {
                            if turn.has_image == true {
                                Label("看图提问 · 仅保留文字", systemImage: "photo").font(.caption).foregroundStyle(.secondary)
                            }
                            if let route = turn.recall_route {
                                Text(route == "focused" ? "已按关键词精简记忆" :
                                     route == "focused_empty" ? "精简检索未找到明确匹配的记忆" :
                                     route == "reranked" ? "已用本地模型重排记忆" :
                                     route == "fallback" ? "重排不可用，已按关键词检索" : "本次仅需关键词检索")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            HStack {
                                Spacer(minLength: 30)
                                Text(turn.prompt).padding(12)
                                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
                            }.textSelection(.enabled)
                            VStack(alignment: .leading, spacing: 10) {
                                Label(turn.model_id ?? "助手", systemImage: "sparkles").font(.caption).foregroundStyle(.secondary)
                                if !turn.output.isEmpty { Text(turn.output).textSelection(.enabled) }
                                if turn.isRunning, turn.has_image == true, turn.output.isEmpty {
                                    HStack(spacing: 12) {
                                        ProgressView()
                                        Text("电脑已收到图片，等待模型输出。可以随时打断。")
                                            .font(.callout).accessibilityIdentifier("waitingForVision")
                                    }
                                } else if turn.isRunning { ProgressView("正在回答…") }
                                else if turn.status != "succeeded" { Text(turn.statusLabel).font(.caption).foregroundStyle(.secondary) }
                                if let error = turn.error { Text(error).font(.caption).foregroundStyle(.red) }
                                if let input = turn.input_tokens, let output = turn.output_tokens, input > 0, output > 0 {
                                    Text("本次 API 用量 · 输入 \(input) · 输出 \(output) token")
                                        .font(.caption).foregroundStyle(.secondary).accessibilityIdentifier("chatTokenUsage")
                                }
                                if !turn.task_ids.isEmpty {
                                    Text("已关联 \(turn.task_ids.count) 个电脑任务，可在“电脑任务”查看进度与审批。").font(.caption)
                                }
                                if !turn.output.isEmpty && !turn.isRunning {
                                    Button { read(turn.output) } label: { Label("朗读", systemImage: "speaker.wave.2") }
                                }
                            }.id("answer-" + turn.id)
                        }
                    }
                }
                .buttonStyle(.borderless)
                .scrollDismissesKeyboard(.interactively)
                .safeAreaInset(edge: .top, spacing: 0) {
                    AdviceCard(card: $advice, reading: $researchResult) { request in
                        advice = nil
                        hush()
                        todayPath = [.footprints(request)]
                        tab = 1
                    }
                }
                .task(id: replyAnchor) {
                    await Task.yield()
                    guard !Task.isCancelled, let id = model.visibleChats.last?.id else { return }
                    withAnimation { proxy.scrollTo("answer-" + id, anchor: .bottom) }
                }
            }
            .background(BriefingTrigger(foreground: tab == 0 && !showPairing, card: $briefing))
            .background(AdvisorTrigger(foreground: tab == 0 && !showPairing && !model.isPairing &&
                !model.sending && model.pending == nil && delegated == nil && researchResult == nil &&
                !voice.isRecording && !voice.isSpeaking && !typingMessage && model.draft.isEmpty &&
                photoTarget == nil && !showSpendingReport && day.sheet == nil && day.agendaDraft == nil,
                card: $advice))
            .navigationTitle("助手")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showPairing = true } label: { Image(systemName: "desktopcomputer") }.accessibilityLabel("配对电脑")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Section {
                            Button("听一次「小管家」", systemImage: "waveform.badge.mic") {
                                Task {
                                    guard canArm else { return }
                                    hush()
                                    await voice.start(wakeWord: true)
                                }
                            }
                            .disabled(!canArm)
                            .accessibilityIdentifier("listenOnce")
                            Toggle("唤醒后直接查本机支出、事项和行程", isOn: $wakeLocalQueries)
                            Toggle("唤醒后直接查已存城市和收藏", isOn: $wakeSavedTrails)
                                .accessibilityIdentifier("wakeSavedTrails")
                            Text("输入框为空时可开启，前台听一次，最长 45 秒。说「小管家，今天花了多少钱」。其他内容仅填入输入框。")
                        }
                        Toggle("普通听写仅用本机识别", isOn: $deviceOnlyVoice)
                        Text("关闭后如本机无法识别，普通听写可能使用 Apple 的语音服务。唤醒和插话始终只用本机识别。")
                        Toggle("自动朗读新回答", isOn: $readReplies)
                            .accessibilityIdentifier("autoRead")
                        Toggle("朗读时允许语音插话", isOn: $bargeWhileReading)
                            .accessibilityIdentifier("autoBarge")
                        Text("插话仅在聊天页朗读时打开麦克风，使用本机中文识别，最长 45 秒。说「停一下」或直接提问，确认文字后再发送。")
                    } label: { Image(systemName: readReplies ? "speaker.wave.2.fill" : "speaker") }
                    .accessibilityLabel("语音设置")
                    .accessibilityIdentifier("voiceOptions")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("新建聊天", systemImage: "square.and.pencil") { model.selectConversation(nil) }
                        ForEach(conversations) { turn in
                            Button(String(turn.prompt.prefix(24))) { model.selectConversation(turn.conversation_id) }
                        }
                    } label: { Image(systemName: "bubble.left.and.bubble.right") }.accessibilityLabel("聊天记录")
                }
            }
            .safeAreaInset(edge: .bottom) { composer }
            .refreshable { do { try await model.refresh() } catch { model.error = error.localizedDescription } }
        }
    }

    private var pages: some View {
        TabView(selection: $tab) {
            chatFeed.tabItem { Label("聊天", systemImage: "bubble.left.and.bubble.right") }.tag(0)

            // Preserve the navigation controller across tab changes. Replacing
            // its identity while a sheet dismisses can crash UIKit on iOS 18.
            NavigationStack(path: $todayPath) {
                TodayView(path: $todayPath, listID: ledgerList)
            }.tabItem { Label("今日", systemImage: "calendar") }.tag(1)

            NavigationStack {
                MemoryView()
                    .id(model.connectionGeneration)
            }.tabItem { Label("记忆", systemImage: "books.vertical") }.tag(2)

            NavigationStack {
                StewardView(voice: voice)
                    .id(model.connectionGeneration)
            }.tabItem { Label("管家", systemImage: "sparkles") }.tag(3)

            NavigationStack {
                ModelSettingsView()
                    .id(model.connectionGeneration)
            }.tabItem { Label("设置", systemImage: "gearshape") }.tag(4)
        }
    }

    private var composed: some View {
        pages
        .sheet(item: $researchResult) { goal in
            if let api = model.api, model.isConnected {
                NavigationStack {
                    GoalDetail(service: GoalService(api: api), initial: goal, voice: voice)
                        .toolbar { ToolbarItem(placement: .confirmationAction) {
                            Button("完成") { researchResult = nil }
                        } }
                }.environmentObject(model)
            }
        }
        .sheet(item: $delegated) { prompt in
            if let api = model.api { QuickResearch(prompt, api: api, voice: voice).environmentObject(model) }
        }
        .sheet(item: $day.activityDraft) { draft in
            ActivityEditor(draft: draft).environmentObject(model).environmentObject(day)
        }
        .sheet(item: $day.sticker) { prompt in StickerEditor(prompt: prompt) }
        .sheet(item: $day.alternatives) { choice in
            ExpenseChoice(alternatives: choice).environmentObject(model).environmentObject(day)
        }
        .sheet(item: $day.sheet) { draft in
            ExpenseEditor(draft: draft).environmentObject(model).environmentObject(day)
        }
        .sheet(item: $day.agendaReview) { review in
            AgendaReviewView(review: review).environmentObject(model).environmentObject(agenda).environmentObject(day)
        }
        .sheet(item: $day.agendaDraft) { draft in
            AgendaEditor(draft: draft).environmentObject(model).environmentObject(agenda).environmentObject(day)
        }
        .background(BookSyncTrigger())
        .environmentObject(mirror)
        .environmentObject(day)
        .environmentObject(agenda)
        .environmentObject(voice)
    }

    private var spoken: some View {
        composed
        .onChange(of: tab) { _, next in
            if next != 0 { model.releaseMemoryConsent() }
            hush()
        }
        .onChange(of: readReplies) { _, enabled in if !enabled { hush() } }
        .onChange(of: bargeWhileReading) { _, enabled in if !enabled && voice.monitoring { hush() } }
        .onChange(of: model.narration) { old, next in
            if let next, readReplies && canRead { voice.receive(next, allowBarge: bargeWhileReading) }
            else if old != nil && next == nil && voice.automatic && voice.isSpeaking { voice.stopSpeaking() }
        }
        .onChange(of: day.reply) { _, reply in
            if reply?.report == nil { showSpendingReport = false }
            if let reply, reply.allowAutomaticRead && readReplies && canRead { read(reply.text) }
        }
        .onChange(of: voice.captured) { old, capture in
            if let capture {
                if capture.session != old?.session { dictationPrefix = model.draft }
                model.draft = dictationPrefix + (dictationPrefix.isEmpty ? "" : " ") + capture.text
            }
        }
        .onChange(of: voice.wakeReady) { _, capture in
            guard let capture, canArm else { return }
            if let lookup = SavedTrailQuery.spoken(capture.text, enabled: wakeSavedTrails) {
                Task {
                    guard canArm && wakeSavedTrails else { return }
                    model.nextContext = .regular
                    model.releaseMemoryConsent()
                    await day.lookupTrail(lookup) { canArm && wakeSavedTrails }
                }
            } else if let query = WakeWindow.query(capture.text, enabled: wakeLocalQueries) {
                Task {
                    if canArm {
                        model.nextContext = .regular
                        await day.command(query, original: capture.text)
                    }
                }
            } else { model.draft = capture.text }
        }
        .onChange(of: voice.bargeCount) { _, _ in
            if delegated != nil { delegated = nil }
            else { interrupt() }
        }
    }

    var body: some View {
        spoken
        .onChange(of: footprints.prefs.researchBinding, initial: true) { _, binding in
            model.observeResearch(for: binding)
        }
        .onChange(of: model.connectionGeneration) { _, _ in
            delegated = nil
            researchResult = nil
            advice = nil
            day.show(day.reply?.allowAutomaticRead == false ? nil : day.reply)
            hush()
        }
        .onChange(of: model.isConnected) { _, connected in
            if !connected { researchResult = nil }
        }
        .onChange(of: voice.audioInterrupted) { _, _ in model.silence() }
        .onChange(of: voice.error) { _, error in if let error { model.error = error; voice.error = nil } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background || (phase == .inactive && !voice.isStarting) { hush() }
            if phase == .background && day.reply?.trail != nil { day.show(nil) }
            if phase == .active, tab == 0 { Task { await day.refreshReport() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: .paymentInboxChanged)) { _ in
            if tab == 1 || day.reply?.report != nil { Task { await day.refresh() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            if tab == 0 { Task { await day.refreshReport() } }
        }
        .onChange(of: showPairing) { _, presented in if presented { hush() } }
        .sheet(isPresented: $showPairing) { PairingView().environmentObject(model) }
        .sheet(item: $photoTarget) { target in
            ImageQuestion(target: target, narrate: readReplies).environmentObject(model)
        }
        .sheet(isPresented: $showSpendingReport, onDismiss: finishReport) {
            if let report = day.reply?.report {
                SpendingReportView(initial: report) { period, offset, filter in
                    pendingLedger = (period, offset, filter)
                    showSpendingReport = false
                }
                    .environmentObject(day).environmentObject(model)
            }
        }
        .alert("助手提示", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("知道了") { model.error = nil }
        } message: { Text(model.error ?? "") }
    }

    private func finishReport() {
        guard let (period, offset, filter) = pendingLedger else { return }
        pendingLedger = nil
        openLedger(period, offset, filter)
    }

    private func openLedger(_ period: BookPeriod, _ offset: Int, _ filter: SpendingFilter) {
        todayPath.removeAll()
        day.choose(period, offset: offset, filter: filter)
        ledgerList = UUID()
        tab = 1
    }

    private var canArm: Bool {
        scenePhase == .active && tab == 0 && !showPairing && delegated == nil && !model.sending &&
        model.pending == nil && model.draft.isEmpty && !model.isPairing && !voice.isStarting && !voice.isRecording &&
        !voice.isSpeaking && !model.visibleChats.contains(where: { $0.isRunning })
    }
    private var canRead: Bool {
        scenePhase == .active && tab == 0 && !showPairing && delegated == nil && !voice.wakeArmed && (!voice.isRecording || voice.monitoring)
    }
    private func lookupSaved(_ query: SavedTrailQuery) {
        model.draft = ""
        Task {
            await day.lookupTrail(query) {
                scenePhase == .active && tab == 0 && model.draft.isEmpty &&
                    !model.sending && !voice.isRecording && !showPairing
            }
        }
    }
    private func hush() { model.silence(); voice.stop() }
    private func read(_ text: String) {
        model.silence()
        voice.speak(text, allowBarge: bargeWhileReading)
    }
    private func interrupt() {
        model.silence()
        Task { await model.interruptReply() }
    }
    private var hasInput: Bool {
        !model.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            !model.sending && !model.isPairing && model.pending == nil
    }

    private func submit() {
        hush()
        typingMessage = false
        let text = model.draft
        if let intent = TrailIntent.parse(text) {
            model.nextContext = .regular
            model.releaseMemoryConsent()
            switch intent {
            case .clarify(let message):
                day.show(DayReply(message))
            case .history(let query): lookupSaved(.history(query))
            case .review(let query): lookupSaved(.review(query))
            case .show(let request):
                model.draft = ""
                day.show(nil)
                todayPath = [.footprints(request)]
                tab = 1
            }
        } else if let request = ResearchPrompt.parse(text), !model.isConnected || model.chatModels != nil {
            model.nextContext = .regular
            if model.isConnected && model.hasMemory && model.api != nil {
                day.show(nil)
                delegated = request
            } else {
                day.show(DayReply("请先连接支持研究任务的电脑。问题已留在输入框，没有发给聊天模型。"))
            }
        } else if ["研究进度", "查看研究进度", "查看目标", "查看电脑任务"].contains(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
            model.nextContext = .regular
            model.draft = ""
            day.show(nil)
            tab = 3
        } else if let sticker = StickerPrompt.parse(text) {
            model.draft = ""
            model.nextContext = .regular
            day.show(nil)
            day.sticker = sticker
        } else if let lookup = OfflineLookup.parse(text) {
            model.draft = ""
            model.nextContext = .regular
            let paired = model.connectionGeneration
            Task {
                if model.connectionGeneration == paired {
                    await day.lookup(lookup, entries: model.offlineMemory, chats: model.chats)
                }
            }
        } else if let command = LocalCommand.parse(text) {
            model.nextContext = .regular
            if case .spending = command { model.draft = "" }
            if case .spendingReport = command { model.draft = "" }
            if case .activityReport = command { model.draft = "" }
            if case .upcoming = command { model.draft = "" }
            Task { await day.command(command, original: text) }
        } else if model.canSend {
            day.show(nil)
            Task { await model.send(narrate: readReplies && canRead) }
        } else {
            day.reply = DayReply("可以说「午餐 25 元」「本周花了多少钱」或「明早八点提醒我带电脑」。其他对话需要连接电脑。")
        }
    }

    private var composer: some View {
        VStack(spacing: 8) {
            if let reply = day.reply {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("本机处理").font(.caption).foregroundStyle(.secondary)
                        Text(reply.text).font(.callout).lineLimit(7).textSelection(.enabled).accessibilityIdentifier("dayReply")
                        if let report = reply.report {
                            Button(report.question.detail == .pending ? "查看待核对线索" : "展开简报",
                                   systemImage: report.question.detail == .pending ? "tray" : "chart.bar") {
                                hush()
                                showSpendingReport = true
                            }
                                .font(.subheadline)
                                .accessibilityIdentifier("expandSpendingReport")
                        } else if let trail = reply.trail {
                            Button("查看足迹", systemImage: "map") {
                                hush()
                                day.show(nil)
                                todayPath = [.footprints(trail)]
                                tab = 1
                            }.font(.subheadline).accessibilityIdentifier("showSavedTrailAnswer")
                        } else if let period = reply.period {
                            Button("查看明细") { openLedger(period, reply.offset, SpendingFilter()) }
                                .font(.subheadline)
                        }
                    }
                    Spacer()
                    Button { read(reply.text) } label: { Image(systemName: "speaker.wave.2") }
                        .accessibilityLabel("朗读本机结果")
                    Button { day.show(nil); voice.stopSpeaking() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("关闭本机结果")
                }.padding(12).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
            if voice.isSpeaking || model.sending || (model.pending != nil && model.pendingError == nil && !model.pendingStop) || model.visibleChats.contains(where: { $0.isRunning }) {
                Button("打断回答") {
                    voice.stop()
                    interrupt()
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if let pending = model.pending {
                VStack(alignment: .leading, spacing: 6) {
                    if let name = pending.model_id { Text(name).font(.caption).foregroundStyle(.secondary) }
                    if pending.use_memory == true { Text("本次允许携带已确认记忆").font(.caption) }
                    if pending.temporary == true { Text("本次不参与记忆和夜间整理").font(.caption) }
                    Text(pending.prompt).lineLimit(3).font(.callout).textSelection(.enabled)
                    if model.pendingStop {
                        Text("正在确认停止。不会重新发送消息。").font(.caption)
                        Button("重试停止") { Task { await model.stopPending() } }
                    } else if let reason = model.pendingError {
                        Text("消息未被接受：" + reason).font(.caption).foregroundStyle(.red)
                        Button("恢复到输入框") { model.editRejectedMessage() }.disabled(model.sending)
                    } else if pending.image_only == true {
                        Text(model.sending ? "正在发送图片和问题…" : "未收到图片回执。可以打断本次回答，不会自动重发。")
                            .font(.caption)
                    } else {
                        Text(model.sending ? "正在发送…" : "发送结果尚未确认，重试会使用同一个请求。").font(.caption)
                        Button("重试发送") { Task { await model.retryPending() } }.disabled(model.sending)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("pendingMessage")
            }
            if model.hasMemory && model.pending == nil {
                ChatContextMenu()
            }
            HStack(alignment: .bottom) {
                if let name = model.visionTarget {
                    Button {
                        hush()
                        typingMessage = false
                        photoTarget = PhotoDestination(modelID: name, generation: model.connectionGeneration, draft: model.draft)
                    } label: { Image(systemName: "photo").font(.title2) }
                    .accessibilityLabel("看图提问").accessibilityIdentifier("askAboutImage")
                    .disabled(model.pending != nil || model.sending || voice.isRecording || voice.isStarting)
                }
                Button {
                    if (voice.isRecording || voice.isStarting) && !voice.monitoring { voice.finishInputManually() }
                    else {
                        hush()
                        interrupt()
                        Task { if scenePhase == .active && tab == 0 { await voice.start(localOnly: deviceOnlyVoice) } }
                    }
                } label: {
                    Image(systemName: (voice.isRecording || voice.isStarting) && !voice.monitoring ? "stop.circle.fill" : "mic.fill")
                        .font(.title2)
                }
                    .accessibilityLabel(voice.isRecording && !voice.monitoring ? "结束录音" : "语音输入并打断回答")
                    .disabled(model.isPairing || model.pendingError != nil)
                TextField("输入消息，或点麦克风说话", text: $model.draft, axis: .vertical)
                    .lineLimit(1...6).textFieldStyle(.roundedBorder)
                    .focused($typingMessage)
                    .disabled((voice.isRecording || voice.isStarting) && !voice.monitoring || model.pending != nil)
                    .accessibilityIdentifier("messageInput")
                Button(action: submit) { Image(systemName: "arrow.up.circle.fill").font(.title) }
                    .accessibilityLabel("发送消息")
                    .accessibilityIdentifier("sendMessage")
                    .disabled(!hasInput || (voice.isRecording || voice.isStarting) && !voice.monitoring)
            }
            if voice.wakeArmed {
                let display = voice.wakePreview.map { $0.isEmpty ? "已唤醒，请说出问题" : $0 } ?? "等待「小管家」 · 前台最多 45 秒"
                Label(display, systemImage: "waveform").lineLimit(2).font(.caption).foregroundStyle(.orange)
            } else if voice.monitoring {
                Label("正在听取插话 · 说「停一下」或直接提问", systemImage: "waveform")
                    .font(.caption).foregroundStyle(.orange)
            } else if voice.isRecording {
                Text("正在录音，结束后可编辑文字再发送（最长 45 秒）").font(.caption).foregroundStyle(.secondary)
            } else if let notice = voice.notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
        }.padding().background(.bar)
    }

}

private struct WelcomeSection: View {
    let pair: () -> Void

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 12) {
                Image(systemName: "laptopcomputer.and.iphone")
                    .font(.system(size: 38, weight: .medium)).foregroundStyle(.tint)
                    .accessibilityHidden(true)
                Text("先从今天开始").font(.title2.bold())
                Text("试试「用微信支付午饭 25 元」，核对后再问「今天微信花了多少钱」。记账、查账和行程都能离线使用。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button(action: pair) {
                    Text("配对电脑").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .accessibilityIdentifier("startPairing")
            }
            .padding(.vertical, 12)
        }
        Section("配对后") {
            feature("waveform", "文字和语音", "打字或点麦克风提问，随时打断回答。")
            feature("books.vertical", "记忆由你确认", "查看整理草稿和来源，修改后再保存。")
            feature("slider.horizontal.3", "控制后台用量", "按任务选择模型，设置上限或暂停。")
        }
    }

    private func feature(_ icon: String, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Image(systemName: icon).frame(width: 24).foregroundStyle(.tint).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 6)
    }
}

struct ComputerTasksView: View {
    @EnvironmentObject private var model: AssistantModel
    @ObservedObject var voice: VoiceController

    var body: some View {
        List {
            if model.tasks.isEmpty {
                Text(model.chatModels == nil ? "让助手提交电脑工作后，任务进度会显示在这里。" :
                    (model.isDemo ? "当前为模拟环境，电脑任务不会实际执行。" : "这里显示桌面任务。研究目标和报告可在「管家」查看。"))
            }
            ForEach(model.tasks) { task in
                Section {
                    Text(task.prompt).font(.headline)
                    Text(task.statusLabel).foregroundStyle(.secondary)
                    if let progress = task.progress, !task.isTerminal { Text(progress).font(.caption) }
                    if !task.output.isEmpty {
                        Text(task.output).textSelection(.enabled)
                        Button { voice.speak(task.output) } label: { Label("朗读结果", systemImage: "speaker.wave.2") }
                    }
                    if task.output_truncated { Text("结果超过当前保存上限，已截断。").font(.caption) }
                    if let error = task.error { Text(error).foregroundStyle(.red) }
                    if let approval = task.approval {
                        Text("需要确认").font(.headline)
                        Text(approval.description).font(.caption).textSelection(.enabled)
                        HStack {
                            Button("允许本次") { Task { await model.decide(task, allow: true) } }
                            Button("拒绝", role: .destructive) { Task { await model.decide(task, allow: false) } }
                        }
                    }
                    if !task.isTerminal {
                        Button("停止任务", role: .destructive) { Task { await model.cancel(task) } }
                            .disabled(task.status == "cancel_requested")
                    }
                }
            }
        }.buttonStyle(.borderless).navigationTitle("电脑任务")
            .safeAreaInset(edge: .bottom) {
                if voice.isSpeaking {
                    Button("停止播报") { voice.stopSpeaking() }.padding().frame(maxWidth: .infinity).background(.bar)
                }
            }
    }
}
