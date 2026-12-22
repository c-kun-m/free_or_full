import Foundation
import Combine

@MainActor
final class AssistantModel: ObservableObject {
    @Published var tasks: [TaskRecord] = []
    @Published var chats: [ChatTurnRecord] = []
    @Published private(set) var conversation: String?
    @Published var draft = "" {
        didSet {
            if draft.allSatisfy(\.isWhitespace) && !oldValue.allSatisfy(\.isWhitespace) {
                releaseMemoryConsent()
            }
            scheduleCacheWrite()
        }
    }
    @Published private(set) var supportsBook = false
    @Published private(set) var supportsRevocation = false
    @Published private(set) var supportsResearchNotices = false
    @Published private(set) var researchRevision: UInt64 = 0
    private var supportsResearchEvents = false
    private var researchSubscription = ResearchSubscription()
    @Published private(set) var supportsFocusedMemory = false
    @Published private(set) var supportsMemoryIndex = false
    @Published private(set) var supportsMemorySelection = false
    @Published private(set) var supportsLibraryIndex = false
    @Published private(set) var indexedModels: [String] = []
    @Published private(set) var deviceID: String?
    @Published private(set) var bookBinding: String?
    @Published private(set) var didRestore = false
    @Published var agentConfigured = false
    @Published private(set) var chatModels: [String]?
    static let flash = "deepseek/deepseek-flash"
    static let pro = "deepseek/deepseek-v4-pro"
    @Published private(set) var recommendedModel: String?
    @Published private(set) var hybridModels: [String] = []
    @Published private(set) var visionModels: [String] = []
    var visionTarget: String? {
        guard isConnected, isPaired, agentConfigured, !isPairing, supportsRequestStop,
              let chatModel, visionModels.contains(chatModel) else { return nil }
        return chatModel
    }
    @Published private(set) var embeddingModel: String?
    var hybridTarget: String? {
        guard hasMemory, isConnected, isPaired, agentConfigured, !isPairing,
              let chatModel, hybridModels.contains(chatModel),
              embeddingModel?.hasPrefix("ollama/") == true else { return nil }
        return embeddingModel
    }
    var focusedTarget: String? {
        guard supportsFocusedMemory, hasMemory, isConnected, isPaired, agentConfigured, !isPairing else { return nil }
        return chatModel
    }
    var indexTarget: IndexTarget? {
        guard supportsMemoryIndex, isConnected, isPaired, agentConfigured, !isPairing,
              let chatModel, indexedModels.contains(chatModel) else { return nil }
        return IndexTarget(model: chatModel, generation: connectionGeneration, selection: selectionGeneration, epoch: epoch)
    }
    enum ContextChoice: Equatable { case regular, recall, focused(String), hybrid(String), indexed(IndexGrant), temporary }
    @Published var nextContext: ContextChoice = .regular
    // An abandoned question cannot grant a different question access to
    // memories. A request to skip context is more restrictive and survives.
    func releaseMemoryConsent() {
        switch nextContext {
        case .hybrid, .focused, .recall, .indexed: nextContext = .regular
        case .regular, .temporary: break
        }
    }
    @Published private(set) var hasMemory = false
    @Published private(set) var offlineMemory: [MemoryEntry]?
    private var memoryRevision = 0
    @Published private(set) var isDemo = false
    @Published private(set) var chatModel: String?
    @Published var error: String?
    @Published var connection = "未连接"
    @Published var connectionIssue: String?
    @Published private(set) var isConnected = false
    @Published private(set) var isPaired = false
    @Published private(set) var isPairing = false
    @Published private var sendingRequest: String?
    var sending: Bool { sendingRequest != nil }
    @Published private(set) var pendingStop = false
    @Published private var narrationRequest: String?
    private var supportsRequestStop = false
    private var supportsStopSignal = false
    private var stopInFlight: String?
    var narration: SpeechUpdate? {
        guard let id = narrationRequest, let turn = chats.first(where: {
            $0.request_id == id && $0.conversation_id == conversation
        }) else { return nil }
        return SpeechUpdate(id: id, status: turn.status, version: turn.version, text: turn.output)
    }
    func silence() { narrationRequest = nil }
    @Published private(set) var pending: ChatCommand?
    @Published private(set) var pendingError: String?
    private(set) var api: (any CompanionTransport)?
    private var eventLoop: Task<Void, Never>?
    private var socket: URLSessionWebSocketTask?
    private var socketAcceptsStop = false
    private var cursor = 0
    private var epoch = 0
    private(set) var connectionGeneration = 0
    private var selectionGeneration = 0
    private var snapshotURL: URL?
    private var cacheWrite: Task<Void, Never>?
    private var pendingUncertain = false
    private let cacheOverride: URL?
    private let makeAPI: @Sendable (ConnectionConfig) throws -> any CompanionTransport
    private let saveCredentials: (ConnectionConfig) throws -> Void
    private let clearCredentials: () throws -> Void

    init(cacheURL: URL? = nil,
         makeAPI: @escaping @Sendable (ConnectionConfig) throws -> any CompanionTransport = { try CompanionAPI(config: $0) },
         clearCredentials: @escaping () throws -> Void = { try CredentialStore.clear() },
         saveCredentials: @escaping (ConnectionConfig) throws -> Void = { try CredentialStore.save($0) }) {
        self.cacheOverride = cacheURL
        self.makeAPI = makeAPI
        self.saveCredentials = saveCredentials
        self.clearCredentials = clearCredentials
    }
    var visibleChats: [ChatTurnRecord] { Array(chats.filter { $0.conversation_id == conversation }.reversed()) }
    var canSend: Bool { isPaired && isConnected && agentConfigured && !sending && !isPairing && pending == nil && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    func chooseChatModel(_ id: String?) {
        guard let chatModels, pending == nil, !sending,
              id.map({ chatModels.contains($0) }) ?? true else { return }
        let previous = chatModel
        chatModel = id
        do {
            try persist()
            agentConfigured = id != nil
            if id != previous { selectConversation(nil) }
        } catch {
            chatModel = previous
            self.error = "无法保存模型选择，请稍后重试。"
        }
    }
    func selectConversation(_ id: String?) {
        silence()
        selectionGeneration += 1
        nextContext = .regular
        conversation = id
    }

    private func persist() throws {
        if let snapshotURL {
            try LocalSnapshot(tasks: tasks, chats: chats, pending: pending, cursor: cursor,
                              draft: draft, pendingError: pendingError, pendingUncertain: pendingUncertain, chatModel: chatModel,
                              offlineMemory: offlineMemory, pendingStop: pendingStop).save(to: snapshotURL)
        }
    }
    func keepMemory(_ items: [MemoryEntry]?, generation: Int) {
        guard generation == connectionGeneration else { return }
        memoryRevision += 1
        offlineMemory = items.map { Array($0.filter(\.offlineAllowed).prefix(50)) }
        do { try persist() }
        catch { self.error = "无法更新离线记忆，请重新连接并刷新。" }
    }
    func refreshOfflineMemory() {
        guard isConnected, let api else { return }
        syncMemory(api)
    }
    private func syncMemory(_ transport: any CompanionTransport) {
        guard offlineMemory != nil else { return }
        let revision = memoryRevision
        let expected = epoch
        let generation = connectionGeneration
        Task { [weak self] in
            guard let entries = try? await transport.post("v2/memories/search",
                    body: MemorySearch(q: "", filter: "offline", offset: 0), as: [MemoryEntry].self),
                  let self, self.epoch == expected, self.memoryRevision == revision else { return }
            self.keepMemory(entries, generation: generation)
        }
    }
    private func scheduleCacheWrite() {
        guard snapshotURL != nil, cacheWrite == nil else { return }
        cacheWrite = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self else { return }
            self.cacheWrite = nil
            do { try self.persist() } catch { self.error = "无法保存本地聊天缓存。" }
        }
    }
    func restore() async {
        defer { didRestore = true }
        guard api == nil, let config = CredentialStore.load() else { return }
        do { try await connect(config) } catch { self.error = error.localizedDescription }
    }
    @discardableResult
    func pair(address: String, fingerprint: String, code: String) async -> Bool {
        guard !isPairing, !sending else { return false }
        guard pending == nil else { error = "请先处理待发送消息，再切换配对电脑。"; return false }
        isPairing = true
        defer { isPairing = false }
        do {
            let temporary = try makeAPI(ConnectionConfig(address: address, fingerprint: fingerprint, token: ""))
            let result: PairingResult
            do {
                result = try await temporary.post("v1/pairings/claim", body: ["code": code.trimmingCharacters(in: .whitespacesAndNewlines), "name": "iPhone"], as: PairingResult.self)
            } catch { await temporary.close(); throw error }
            await temporary.close()
            let config = ConnectionConfig(address: address, fingerprint: fingerprint, token: result.token)
            try await connect(config, replacingCredentials: true)
            return true
        } catch { self.error = error.localizedDescription; return false }
    }
    // Losing the response to a revoke must not be presented as confirmation.
    // A failed attempt preserves the token so the user can check the host or retry.
    func unpair(revoke: Bool, book: DayBook = .shared) async throws {
        guard !sending, !isPairing, isPaired, let transport = api else {
            throw ClientError.message("请等当前请求完成。")
        }
        isPairing = true
        defer { isPairing = false }
        if revoke {
            guard supportsRevocation, isConnected else { throw ClientError.message("请先连接支持撤销的电脑。") }
            do {
                let result = try await transport.post("v2/device/revoke", body: ["confirm": true], as: Acceptance.self)
                guard result.accepted else { throw ClientError.message("电脑未确认撤销。") }
            } catch {
                throw ClientError.message("未收到电脑的撤销确认。请重连或从电脑端核对设备列表。")
            }
        }
        try clearCredentials()
        pause()
        let oldFile = snapshotURL
        let oldBinding = bookBinding
        connectionGeneration += 1
        memoryRevision += 1
        snapshotURL = nil
        api = nil
        isPaired = false
        deviceID = nil
        supportsRequestStop = false
        supportsStopSignal = false
        supportsBook = false
        supportsRevocation = false
        supportsResearchNotices = false
        supportsResearchEvents = false
        researchSubscription.disconnected()
        supportsFocusedMemory = false
        supportsMemoryIndex = false
        supportsMemorySelection = false
        supportsLibraryIndex = false
        indexedModels = []
        bookBinding = nil
        stopInFlight = nil
        chatModels = nil
        recommendedModel = nil
        hybridModels = []
        visionModels = []
        embeddingModel = nil
        chatModel = nil
        agentConfigured = false
        isDemo = false
        hasMemory = false
        offlineMemory = nil
        clearPending()
        draft = ""
        cursor = 0
        tasks = []
        chats = []
        selectConversation(nil)
        connectionIssue = nil
        connection = "未连接"
        await transport.close()
        try await retire(file: oldFile, binding: oldBinding, book: book)
    }

    // A new pairing has a different token even on the same computer. Never
    // carry the previous cache, an in-flight mirror lease, or a draft across.
    private func retire(file: URL?, binding: String?, book: DayBook) async throws {
        var problems: [String] = []
        if let file, FileManager.default.fileExists(atPath: file.path) {
            do {
                guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw ClientError.message("缓存路径无效。")
                }
                try FileManager.default.removeItem(at: file)
            } catch { problems.append("未能删除旧聊天缓存") }
        }
        do {
            if let binding, try await book.session(binding) != nil {
                try await book.pauseMirror(binding: binding)
            }
        } catch { problems.append("未能暂停旧账本同步") }
        guard problems.isEmpty else {
            throw ClientError.message("已离开原配对，但" + problems.joined(separator: "、") + "。")
        }
    }
    // Injected transport/cache allow the real client state machine to run in XCTest.
    func connect(_ config: ConnectionConfig, startEvents: Bool = true, replacingCredentials: Bool = false,
                 book: DayBook = .shared) async throws {
        let unpairedDraft = isPaired ? "" : draft
        let nextCache = try cacheOverride ?? LocalSnapshot.fileURL(config: config)
        let nextAPI = try makeAPI(config)
        // Validate both client and cache location before changing Keychain.
        if replacingCredentials {
            do { try saveCredentials(config) }
            catch { await nextAPI.close(); throw error }
        }
        let previous = api
        let oldFile = snapshotURL
        let oldBinding = bookBinding
        let newBinding = LocalSnapshot.binding(config)
        let switching = oldBinding != nil && oldBinding != newBinding
        pause()
        connectionGeneration += 1
        agentConfigured = false
        sendingRequest = nil
        supportsRequestStop = false
        supportsStopSignal = false
        supportsBook = false
        supportsRevocation = false
        supportsResearchNotices = false
        supportsResearchEvents = false
        researchSubscription.disconnected()
        supportsFocusedMemory = false
        supportsMemoryIndex = false
        supportsMemorySelection = false
        supportsLibraryIndex = false
        indexedModels = []
        deviceID = nil
        bookBinding = nil
        stopInFlight = nil
        chatModels = nil
        recommendedModel = nil
        hybridModels = []
        visionModels = []
        embeddingModel = nil
        hasMemory = false
        isDemo = false
        api = nextAPI
        snapshotURL = nextCache
        bookBinding = newBinding
        let cached = switching && oldFile == nextCache ? nil : LocalSnapshot.load(from: nextCache)
        cursor = cached?.cursor ?? 0
        chatModel = cached?.chatModel
        offlineMemory = cached?.offlineMemory?.filter(\.offlineAllowed)
        memoryRevision += 1
        tasks = cached?.tasks ?? []
        chats = cached?.chats ?? []
        selectConversation(chats.first?.conversation_id)
        pending = cached?.pending
        pendingStop = pending != nil && cached?.pendingStop == true
        pendingError = cached?.pendingError
        pendingUncertain = cached?.pendingUncertain ?? (cached?.pending != nil && cached?.pendingError == nil)
        if pending?.image_only == true, pendingError == nil {
            pendingStop = true
            pendingUncertain = true
        }
        draft = cached?.draft ?? unpairedDraft
        isPaired = true
        connectionIssue = nil
        if switching {
            do { try await retire(file: oldFile, binding: oldBinding, book: book) }
            catch { self.error = error.localizedDescription }
        }
        await previous?.close()
        if startEvents { await resume() }
    }
    func refresh() async throws {
        guard let api else { return }
        let expected = epoch
        let response = try await api.get("v1/snapshot", as: AppSnapshot.self)
        guard expected == epoch, response.cursor >= cursor else { return }
        // Merge concurrent acceptance/live updates; an earlier snapshot must not erase them.
        for record in response.tasks { merge(record) }
        for turn in response.chats { merge(turn) }
        cursor = response.cursor
        try persist()
    }
    func synchronize() async throws {
        guard let api else { return }
        let expected = epoch
        let info = try await api.get("v1/info", as: ServiceInfo.self)
        try await refresh()
        guard expected == epoch else { return }
        chatModels = info.assistant.chat_models
        isDemo = info.assistant.demo == true
        recommendedModel = !isDemo && info.assistant.recommended_model == Self.flash &&
            chatModels?.contains(Self.flash) == true ? Self.flash : nil
        visionModels = (info.assistant.vision_models ?? []).filter {
            !isDemo && ($0.hasPrefix("ollama/") || $0 == Self.flash) && chatModels?.contains($0) == true
        }
        // Older companions only supported local generation with embeddings.
        hybridModels = (chatModels ?? []).filter { id in
            guard !isDemo else { return false }
            if id.hasPrefix("ollama/") { return info.assistant.hybrid_models?.contains(id) ?? true }
            return (id == Self.flash || id == Self.pro) && info.assistant.hybrid_models?.contains(id) == true
        }
        supportsRequestStop = info.assistant.stop_by_request == true
        supportsStopSignal = supportsRequestStop && info.assistant.stop_signal == true
        supportsBook = info.assistant.expense_sync == true
        supportsRevocation = info.assistant.device_revoke == true
        supportsResearchNotices = info.assistant.research_notices == true
        supportsResearchEvents = supportsResearchNotices && supportsStopSignal && info.assistant.research_events == true
        deviceID = info.assistant.device_id
        hasMemory = info.assistant.memory == true
        supportsMemoryIndex = !isDemo && hasMemory && info.assistant.memory_index == true
        supportsMemorySelection = supportsMemoryIndex && info.assistant.memory_selection == true
        supportsLibraryIndex = !isDemo && info.assistant.library_index == true
        indexedModels = (chatModels ?? []).filter { id in
            supportsMemoryIndex && info.assistant.indexed_models?.contains(id) == true &&
                (id.hasPrefix("ollama/") || id == Self.flash || id == Self.pro)
        }
        supportsFocusedMemory = hasMemory && info.assistant.focused_memory == true
        if case .focused(let chosen) = nextContext, !supportsFocusedMemory || chosen != chatModel {
            nextContext = .regular
        }
        embeddingModel = info.assistant.embedding_model
        if case .hybrid(let chosen) = nextContext, chosen != embeddingModel || !hybridModels.contains(chatModel ?? "") {
            nextContext = .regular
            error = "电脑上的检索模型已变更，请重新选择本次是否使用记忆。"
        }
        if hasMemory { syncMemory(api) }
        else {
            nextContext = .regular
            if offlineMemory != nil { keepMemory(nil, generation: connectionGeneration) }
        }
        if let chatModels {
            if !chatModels.contains(chatModel ?? "") {
                releaseMemoryConsent()
                chatModel = isDemo ? chatModels.first : nil
                try persist()
            }
            agentConfigured = info.assistant.configured && chatModel != nil
        } else {
            chatModel = nil
            agentConfigured = info.assistant.configured
        }
        isConnected = true
        if case .indexed(let grant) = nextContext,
           grant.target != indexTarget || (grant.selection != nil && !supportsMemorySelection) {
            nextContext = .regular
            error = "混合检索配置已变化，请重新选择本次是否使用索引。"
        }
        connection = "已连接"
        connectionIssue = nil
        if pendingStop { await stopPending() }
    }
    func resume() async {
        guard let api, eventLoop == nil else { return }
        let expected = epoch
        connection = "正在连接"
        eventLoop = Task { [weak self] in
            defer { if let self, self.epoch == expected { self.eventLoop = nil } }
            var delay = 1
            while !Task.isCancelled {
                guard let self, self.epoch == expected else { return }
                do {
                    try await self.synchronize()
                    guard self.epoch == expected, !Task.isCancelled else { return }
                    let interrupt = self.supportsStopSignal
                    let stream = await api.events(after: self.cursor, interrupt: interrupt)
                    guard self.epoch == expected, !Task.isCancelled else { stream.cancel(with: .goingAway, reason: nil); return }
                    self.socket = stream
                    self.socketAcceptsStop = interrupt
                    self.researchSubscription.disconnected()
                    self.updateResearchSubscription()
                    delay = 1
                    while !Task.isCancelled {
                        let frame = try await stream.receive()
                        let data: Data
                        switch frame {
                        case .string(let text): data = Data(text.utf8)
                        case .data(let bytes): data = bytes
                        @unknown default: continue
                        }
                        let event = try JSONDecoder().decode(EventMessage.self, from: data)
                        guard self.epoch == expected else { return }
                        if event.type == "research.refresh" {
                            if self.researchSubscription.accepts(event, binding: self.bookBinding) {
                                self.researchRevision &+= 1
                            }
                            continue
                        }
                        if event.event_seq <= self.cursor { continue }
                        if let id = event.payload.chat_id,
                           event.payload.needsRefresh(cachedVersion: self.chats.first { $0.id == id }?.version) {
                            let turn = try await api.get("v1/chats/" + id, as: ChatTurnRecord.self)
                            guard self.epoch == expected else { return }
                            self.merge(turn)
                        } else if let id = event.payload.task_id,
                                  event.payload.needsRefresh(cachedVersion: self.tasks.first { $0.id == id }?.version) {
                            let record = try await api.get("v1/tasks/" + id, as: TaskRecord.self)
                            guard self.epoch == expected else { return }
                            self.merge(record)
                        }
                        self.cursor = max(self.cursor, event.event_seq)
                        self.scheduleCacheWrite()
                    }
                } catch {
                    // Do not let an old connection close a newly paired socket.
                    guard self.epoch == expected, !Task.isCancelled else { return }
                    self.socket?.cancel(with: .goingAway, reason: nil)
                    self.socket = nil
                    self.socketAcceptsStop = false
                    self.researchSubscription.disconnected()
                    self.silence()
                    self.releaseMemoryConsent()
                    self.isConnected = false
                    self.connectionIssue = error.localizedDescription
                    if (error as? ClientError)?.requiresPairing == true {
                        self.keepMemory(nil, generation: self.connectionGeneration)
                        self.connection = "配对已失效，请重新配对"
                        return
                    }
                    self.connection = "连接中断，正在重连"
                    try? await Task.sleep(for: .seconds(delay))
                    delay = min(delay * 2, 15)
                }
            }
        }
    }
    func reconnect() async { pause(); await resume() }
    func pause() {
        silence()
        releaseMemoryConsent()
        cacheWrite?.cancel(); cacheWrite = nil
        try? persist()
        epoch += 1
        eventLoop?.cancel(); eventLoop = nil
        socket?.cancel(with: .goingAway, reason: nil); socket = nil
        socketAcceptsStop = false
        researchSubscription.disconnected()
        isConnected = false
        connection = "连接已暂停"
    }
    private func merge(_ turn: ChatTurnRecord) {
        if let old = chats.first(where: { $0.id == turn.id }), old.version > turn.version { return }
        chats.removeAll { $0.id == turn.id }; chats.append(turn)
        chats.sort { $0.created_at > $1.created_at }
        chats = Array(chats.prefix(100))
    }
    private func merge(_ task: TaskRecord) {
        if let old = tasks.first(where: { $0.id == task.id }), old.version > task.version { return }
        tasks.removeAll { $0.id == task.id }; tasks.append(task)
        tasks.sort { $0.created_at > $1.created_at }
        tasks = Array(tasks.prefix(100))
    }
    func send(narrate: Bool = false) async {
        guard canSend else { return }
        var index: String?
        var picks: [String]?
        if case .indexed(let grant) = nextContext {
            guard grant.permits(indexTarget, draft: draft, supportsSelection: supportsMemorySelection) else {
                error = "本次索引授权已失效。问题尚未发送，请重新确认。"
                nextContext = .regular
                return
            }
            index = grant.snapshot
            picks = grant.selection?.choices
        }
        var focused = false
        if case .focused(let chosen) = nextContext {
            guard chosen == focusedTarget else {
                error = "精简检索或对话模型已变更，请重新确认。问题尚未发送。"
                nextContext = .regular
                return
            }
            focused = true
        }
        var ranker: String?
        if case .hybrid(let chosen) = nextContext {
            guard chosen == hybridTarget else {
                error = "本地检索配置已变更，请重新选择。"
                nextContext = .regular
                return
            }
            ranker = chosen
        }
        let original = draft
        silence()
        pendingStop = false
        pending = ChatCommand(request_id: UUID().uuidString, prompt: original, conversation_id: conversation, model_id: chatModel,
            use_memory: hasMemory && (nextContext == .recall || ranker != nil || focused || index != nil) ? true : nil,
            temporary: hasMemory && nextContext == .temporary ? true : nil, embedding_model: ranker,
            focused_memory: focused ? true : nil, memory_index: index, memory_selection: picks)
        pendingError = nil
        pendingUncertain = false
        draft = ""
        do { try persist() } catch {
            pending = nil; draft = original
            self.error = "无法保存待发送请求，尚未提交：" + error.localizedDescription
            return
        }
        if narrate { narrationRequest = pending?.request_id }
        nextContext = .regular
        await retryPending()
    }
    func sendPhoto(_ jpeg: Data, question: String, modelID: String, generation: Int, narrate: Bool = false,
                   cloudConsent: Bool = false) async {
        guard generation == connectionGeneration, visionTarget == modelID, !sending, pending == nil,
              cloudConsent == (modelID == Self.flash),
              !jpeg.isEmpty, jpeg.count <= ImageChatUpload.maxBytes, question.unicodeScalars.count <= 2000,
              !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error = "图片未发送。请检查连接、模型、问题长度和图片大小，再重新确认。"
            return
        }
        let original = draft
        silence()
        pending = ChatCommand(request_id: UUID().uuidString, prompt: question, conversation_id: nil,
                              model_id: modelID, temporary: true, image_only: true)
        pendingStop = false
        pendingError = nil
        pendingUncertain = true
        draft = ""
        // The snapshot contains only the question and request ID. If the app
        // exits before receiving a reply it may reconcile/stop, never re-upload.
        do { try persist() }
        catch {
            clearPending()
            draft = original
            self.error = "无法保存图片问题的发送状态，尚未提交。"
            return
        }
        if narrate { narrationRequest = pending?.request_id }
        nextContext = .regular
        await transmit(jpeg: jpeg, cloudConsent: cloudConsent)
    }
    func retryPending() async {
        guard pending?.image_only != true else { return }
        await transmit(jpeg: nil)
    }
    private func transmit(jpeg: Data?, cloudConsent: Bool = false) async {
        guard !sending, !isPairing, !pendingStop, pendingError == nil, let api, let command = pending else { return }
        guard (command.image_only == true) == (jpeg != nil) else { return }
        if let picks = command.memory_selection {
            guard supportsMemorySelection, command.memory_index != nil, IndexGrant.Selection.valid(picks) else {
                error = "无法按原先选定的范围发送记忆。请检查电脑版本或撤销本次发送。"
                return
            }
        }
        if let index = command.memory_index {
            guard let target = indexTarget, command.model_id == target.model, command.use_memory == true,
                  command.temporary != true, command.embedding_model == nil, command.focused_memory != true,
                  jpeg == nil, MemoryIndexStatus.validToken(index) else {
                error = "当前电脑或模型不支持之前确认的索引检索。待发送请求已保留，请检查连接或撤销。"
                return
            }
        }
        if command.focused_memory == true {
            guard let target = focusedTarget, command.model_id == target, command.use_memory == true,
                  command.temporary != true, command.embedding_model == nil, jpeg == nil else {
                error = "当前电脑或模型无法按之前确认的方式检索记忆。待发送请求已保留，请核对连接或撤销。"
                return
            }
        }
        let expected = connectionGeneration
        let selected = selectionGeneration
        let wasUncertain = jpeg == nil && pendingUncertain
        sendingRequest = command.request_id
        defer { if sendingRequest == command.request_id { sendingRequest = nil } }
        // Persist the in-flight ambiguity before transmission, including across process termination.
        do { pendingUncertain = true; if jpeg == nil { try persist() } }
        catch { pendingUncertain = wasUncertain; self.error = "无法保存发送状态，尚未重试：" + error.localizedDescription; return }
        do {
            let turn: ChatTurnRecord
            if let jpeg {
                guard let modelID = command.model_id else { throw ClientError.message("未找到看图模型。") }
                let upload = ImageChatUpload(request_id: command.request_id, model_id: modelID, prompt: command.prompt,
                                             jpeg: jpeg, cloud_consent: cloudConsent ? true : nil)
                turn = try await api.post("v2/image-chats", body: upload, as: ChatTurnRecord.self)
                guard turn.has_image == true, turn.model_id == modelID else { throw ClientError.message("电脑未确认图片问题。") }
            } else {
                turn = try await api.post("v1/chats", body: command, as: ChatTurnRecord.self)
            }
            guard expected == connectionGeneration, pending?.request_id == command.request_id else { return }
            guard turn.request_id == command.request_id else { throw ClientError.message("电脑回执与当前消息不符。") }
            if let index = command.memory_index, turn.memory_index != index || turn.model_id != command.model_id ||
                turn.memory_selection != command.memory_selection {
                throw ClientError.message("电脑回执中的索引或对话模型不匹配，请检查聊天记录。")
            }
            let shouldStop = pendingStop
            clearPending()
            if selectionGeneration == selected { conversation = turn.conversation_id }
            merge(turn)
            if shouldStop && turn.isRunning {
                await cancelTurn(turn, using: api, generation: expected)
            }
            if expected == connectionGeneration {
                do { try persist() } catch { self.error = "无法保存本地聊天记录。" }
            }
            // The acceptance already contains the authoritative record. Events deliver later changes.
        } catch {
            guard expected == connectionGeneration else { return }
            guard pending?.request_id == command.request_id else { return }
            silence()
            if pendingStop && supportsRequestStop { await stopPending(); return }
            if (error as? ClientError)?.rejectedSubmission == true && !wasUncertain {
                pendingStop = false
                pendingError = error.localizedDescription
                pendingUncertain = false
                try? persist()
            } else if jpeg != nil {
                await stopPending()
                if expected == connectionGeneration && pending == nil {
                    self.error = "图片请求的回执丢失，已核对停止状态。请查看聊天记录，不会自动重发图片。"
                }
                return
            }
            self.error = error.localizedDescription
        }
    }
    func editRejectedMessage() {
        guard !sending, let command = pending, pendingError != nil else { return }
        let oldDraft = draft
        let oldError = pendingError
        draft = command.prompt; selectConversation(command.conversation_id)
        pending = nil; pendingError = nil; pendingUncertain = false
        do { try persist() } catch {
            pending = command; pendingError = oldError; draft = oldDraft
            self.error = "无法保存草稿，请重试。"
        }
    }
    private func clearPending() {
        pending = nil
        pendingError = nil
        pendingStop = false
        pendingUncertain = false
        sendingRequest = nil
    }
    func observeResearch(for binding: String?) {
        researchSubscription.consent = binding
        updateResearchSubscription()
    }

    private func updateResearchSubscription() {
        guard isConnected, let socket, socketAcceptsStop,
              let frame = researchSubscription.update(binding: bookBinding, supported: supportsResearchEvents)
        else { return }
        // A lost hint is harmless. The ordinary foreground/reconnect check
        // reads existing previews and no notification can execute a goal.
        socket.send(.string(frame)) { _ in }
    }

    private func signalInterrupt(_ id: String) {
        // Never wait for a socket write or treat it as confirmation. HTTPS
        // still handles a late POST, a lost event stream and durable receipt.
        guard supportsStopSignal, socketAcceptsStop, let socket, socket.state == .running,
              let frame = ChatInterrupt.frame(id) else { return }
        socket.send(.string(frame)) { _ in }
    }
    private func cancelTurn(_ turn: ChatTurnRecord, using transport: any CompanionTransport, generation: Int) async {
        guard connectionGeneration == generation else { return }
        signalInterrupt(turn.request_id)
        do {
            let stopped = try await transport.post("v1/chats/" + turn.id + "/cancel", body: [String: String](), as: ChatTurnRecord.self)
            guard generation == connectionGeneration, stopped.id == turn.id else { return }
            merge(stopped)
        } catch { if generation == connectionGeneration { self.error = "停止回答尚未确认，" + error.localizedDescription } }
    }
    func stopPending() async {
        guard let api, let command = pending, pendingError == nil, pendingUncertain else { return }
        let id = command.request_id
        let expected = connectionGeneration
        guard stopInFlight != id else { return }
        stopInFlight = id
        defer { if expected == connectionGeneration && stopInFlight == id { stopInFlight = nil } }
        silence()
        signalInterrupt(id)
        pendingStop = true
        try? persist()
        do {
            if supportsRequestStop {
                let ack = try await api.post("v2/chat-stops", body: ["request_id": id], as: ChatStop.self)
                guard expected == connectionGeneration, pending?.request_id == id else { return }
                guard ack.accepted, ack.request_id == id, ack.chat == nil || ack.chat?.request_id == id else {
                    throw ClientError.message("停止回执与请求不符。")
                }
                if let turn = ack.chat { merge(turn) }
            } else {
                // Older companions cannot reject an out-of-order POST. Never
                // resubmit the prompt to discover whether it was received.
                if sending { return }
                try await refresh()
                guard expected == connectionGeneration, pending?.request_id == id else { return }
                guard let turn = chats.first(where: { $0.request_id == id }) else {
                    throw ClientError.message("旧版电脑服务没有返回消息记录，请检查连接并升级服务。")
                }
                if turn.isRunning {
                    let stopped = try await api.post("v1/chats/" + turn.id + "/cancel", body: [String: String](), as: ChatTurnRecord.self)
                    guard expected == connectionGeneration, pending?.request_id == id, stopped.id == turn.id else { return }
                    merge(stopped)
                }
            }
            clearPending()
            do { try persist() } catch { self.error = "无法保存停止状态。" }
        } catch {
            if expected == connectionGeneration && pending?.request_id == id {
                self.error = "停止回答尚未确认，" + error.localizedDescription
            }
        }
    }
    func interruptReply() async {
        silence()
        guard let api else { return }
        let expected = connectionGeneration
        let targets = visibleChats.filter { $0.isRunning && $0.request_id != pending?.request_id }
        if pending != nil { await stopPending() }
        for turn in targets { await cancelTurn(turn, using: api, generation: expected) }
        if expected == connectionGeneration { try? persist() }
    }
    func cancel(_ task: TaskRecord) async {
        guard let api else { return }
        let expected = connectionGeneration
        do {
            let record = try await api.post("v1/tasks/" + task.id + "/cancel", body: [String: String](), as: TaskRecord.self)
            guard expected == connectionGeneration else { return }
            merge(record); try persist()
        } catch { if expected == connectionGeneration { self.error = error.localizedDescription } }
    }
    func decide(_ task: TaskRecord, allow: Bool) async {
        guard let api, let approval = task.approval else { return }
        let expected = connectionGeneration
        struct Decision: Encodable, Sendable { let approval_id: String; let allow: Bool }
        do {
            _ = try await api.post("v1/tasks/" + task.id + "/approval", body: Decision(approval_id: approval.id, allow: allow), as: Acceptance.self)
            guard expected == connectionGeneration else { return }
            try await refresh()
        } catch { if expected == connectionGeneration { self.error = error.localizedDescription } }
    }
}
