import XCTest
@testable import PhoneAssistant

private actor TestTransport: CompanionTransport {
    var requests: [ChatCommand] = []
    var info = #"{"assistant":{"configured":true}}"#
    func enableRevocation() {
        info = #"{"assistant":{"configured":true,"device_revoke":true,"expense_sync":true,"device_id":"phone"}}"#
    }
    func liveModels() {
        info = #"{"assistant":{"configured":true,"demo":false,"memory":true,"chat_models":["openai/test","ollama/local"]}}"#
    }
    func focusedModels() {
        info = #"{"assistant":{"configured":true,"demo":false,"memory":true,"focused_memory":true,"chat_models":["deepseek/deepseek-flash","deepseek/deepseek-v4-pro"]}}"#
    }
    func indexedModels(canSelect: Bool = false) {
        info = #"{"assistant":{"configured":true,"demo":false,"memory":true,"memory_index":true,"library_index":true,"chat_models":["deepseek/deepseek-flash","deepseek/deepseek-v4-pro","ollama/test","openai/test"],"indexed_models":["deepseek/deepseek-flash","ollama/test","openai/test","ollama/unknown"]}}"#
        if canSelect {
            info = info.replacingOccurrences(of: #""memory_index":true"#, with: #""memory_index":true,"memory_selection":true"#)
        }
    }
    private var images: [ImageChatUpload] = []
    func imageModels() {
        info = #"{"assistant":{"configured":true,"demo":false,"stop_by_request":true,"memory":true,"chat_models":["openai/test","ollama/local"],"vision_models":["openai/test","ollama/local","ollama/missing"]}}"#
    }
    func uploads() -> [ImageChatUpload] { images }
    func rankingModels() {
        info = #"{"assistant":{"configured":true,"demo":false,"memory":true,"chat_models":["openai/test","ollama/local"],"embedding_model":"ollama/ranker"}}"#
    }
    func deepSeekModels() {
        info = #"{"assistant":{"configured":true,"demo":false,"memory":true,"stop_by_request":true,"chat_models":["deepseek/deepseek-flash","deepseek/deepseek-v4-pro"],"recommended_model":"deepseek/deepseek-flash","vision_models":["deepseek/deepseek-flash","deepseek/deepseek-v4-pro"],"embedding_model":"ollama/local-embedding","hybrid_models":["deepseek/deepseek-flash","deepseek/deepseek-v4-pro"]}}"#
    }
    private var stopIDs: [String] = []
    private var simulateStopFailure = false
    func enableEarlyStop(fail: Bool = false) {
        info = #"{"assistant":{"configured":true,"stop_by_request":true}}"#
        simulateStopFailure = fail
    }
    func stops() -> [String] { stopIDs }
    func requestModels() -> [String?] { requests.map(\.model_id) }
    var nextError: ClientError?
    var snapshot = #"{"tasks":[],"chats":[],"cursor":0}"#
    var closed = 0
    var hold = false
    var held: CheckedContinuation<Void, Never>?
    func setError(_ error: ClientError) { nextError = error }
    func setSnapshot(_ json: String) { snapshot = json }
    func holdNext() { hold = true }
    func release() { held?.resume(); held = nil }
    func requestIDs() -> [String] { requests.map(\.request_id) }
    func get<T: Decodable & Sendable>(_ path: String, as: T.Type) async throws -> T {
        let json = path == "v1/info" ? info : snapshot
        return try JSONDecoder().decode(T.self, from: Data(json.utf8))
    }
    func put<T: Decodable & Sendable, B: Encodable & Sendable>(_ path: String, body: B, as: T.Type) async throws -> T {
        throw ClientError.message("Unexpected PUT")
    }
    func post<T: Decodable & Sendable, B: Encodable & Sendable>(_ path: String, body: B, as: T.Type) async throws -> T {
        if path == "v2/device/revoke" {
            if let error = nextError { nextError = nil; throw error }
            let params = try JSONDecoder().decode([String:Bool].self, from: JSONEncoder().encode(body))
            guard params == ["confirm":true] else { throw ClientError.message("Missing confirmation") }
            return try JSONDecoder().decode(T.self, from: Data(#"{"accepted":true}"#.utf8))
        }
        if path == "v1/pairings/claim" {
            if let error = nextError { nextError = nil; throw error }
            return try JSONDecoder().decode(T.self, from: Data(#"{"device_id":"phone","token":"credential"}"#.utf8))
        }
        if path == "v2/chat-stops" {
            let input = try JSONDecoder().decode([String: String].self, from: JSONEncoder().encode(body))
            let id = input["request_id"] ?? ""
            stopIDs.append(id)
            if simulateStopFailure { throw ClientError.message("Stop timed out") }
            let data = try JSONSerialization.data(withJSONObject: ["accepted": true, "request_id": id])
            return try JSONDecoder().decode(T.self, from: data)
        }
        if path == "v2/image-chats", let upload = body as? ImageChatUpload {
            images.append(upload)
            if hold { hold = false; await withCheckedContinuation { held = $0 } }
            if let error = nextError { nextError = nil; throw error }
            let result = ChatTurnRecord(id: "image-turn", request_id: upload.request_id,
                conversation_id: "photo", prompt: upload.prompt, output: "回答", status: "succeeded",
                error: nil, task_ids: [], created_at: "2026-12-20T00:00:00Z", version: 2,
                model_id: upload.model_id, has_image: true)
            return try JSONDecoder().decode(T.self, from: JSONEncoder().encode(result))
        }
        let command = try JSONDecoder().decode(ChatCommand.self, from: JSONEncoder().encode(body))
        requests.append(command)
        if hold { hold = false; await withCheckedContinuation { held = $0 } }
        if let error = nextError { nextError = nil; throw error }
        let result = ChatTurnRecord(id: "turn-" + command.request_id, request_id: command.request_id,
            conversation_id: command.conversation_id ?? "conversation", prompt: command.prompt, output: "回答",
            status: "succeeded", error: nil, task_ids: [], created_at: "2026-11-13T00:00:00Z", version: 2,
            model_id: command.model_id, memory_index: command.memory_index, memory_selection: command.memory_selection)
        return try JSONDecoder().decode(T.self, from: JSONEncoder().encode(result))
    }
    func events(after: Int, interrupt: Bool) -> URLSessionWebSocketTask { URLSession.shared.webSocketTask(with: URL(string: "wss://localhost")!) }
    func close() { closed += 1 }
}

@MainActor
final class AssistantModelTests: XCTestCase {
    private let config = ConnectionConfig(address: "https://localhost:4318", fingerprint: String(repeating: "a", count: 64), token: "test-token")
    private func makeModel(_ transport: TestTransport, cache: URL? = nil) async throws -> (AssistantModel, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = cache ?? directory.appendingPathComponent("cache.json")
        let model = AssistantModel(cacheURL: file, makeAPI: { _ in transport }, saveCredentials: { _ in })
        addTeardownBlock { @MainActor in model.pause(); try? FileManager.default.removeItem(at: directory) }
        try await model.connect(config, startEvents: false)
        try await model.synchronize()
        return (model, file)
    }
    func testStopSignalAcceptsOnlyBoundedRequestIDs() {
        for valid in ["z", "aZ09_-", UUID().uuidString, String(repeating: "Q", count: 100)] {
            XCTAssertEqual(ChatInterrupt.frame(valid), "stop " + valid)
        }
        for invalid in ["", "x\n", "a b", "x/y", "中文", "a.", "a\u{0}", String(repeating: "0", count: 101)] {
            XCTAssertNil(ChatInterrupt.frame(invalid))
        }
    }
    func testImageRequiresExplicitLocalModelAndNeverPersistsPayload() async throws {
        let transport = TestTransport()
        await transport.imageModels()
        let (model, file) = try await makeModel(transport)
        XCTAssertEqual(model.visionModels, ["ollama/local"])
        model.chooseChatModel("openai/test")
        XCTAssertNil(model.visionTarget)
        let generation = model.connectionGeneration
        let bytes = Data("synthetic-image-content".utf8)
        await model.sendPhoto(bytes, question: "图片内容", modelID: "openai/test", generation: generation)
        model.chooseChatModel("ollama/local")
        let target = try XCTUnwrap(model.visionTarget)
        await model.sendPhoto(bytes, question: "旧连接", modelID: target, generation: generation - 1)
        await model.sendPhoto(Data(repeating: 1, count: ImageChatUpload.maxBytes + 1), question: "太大", modelID: target, generation: generation)
        model.draft = "看图"
        model.selectConversation("earlier")
        model.nextContext = .recall
        await model.sendPhoto(bytes, question: "描述", modelID: target, generation: generation, narrate: true)
        let uploads = await transport.uploads()
        XCTAssertEqual(uploads.map(\.prompt), ["描述"])
        XCTAssertEqual(uploads.first?.jpeg, bytes)
        XCTAssertEqual(model.conversation, "photo")
        XCTAssertEqual(model.narration?.text, "回答")
        XCTAssertTrue(model.draft.isEmpty)
        XCTAssertNil(model.pending)
        XCTAssertEqual(LocalSnapshot.load(from: file)?.chats.first?.has_image, true)
        let snapshot = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        XCTAssertFalse(snapshot.contains(bytes.base64EncodedString()))
        XCTAssertFalse(snapshot.contains("jpeg"))
    }
    func testDeepSeekDoesNotSelectOrUploadWithoutConsent() async throws {
        let transport = TestTransport()
        await transport.deepSeekModels()
        let (model, file) = try await makeModel(transport)
        XCTAssertEqual(model.recommendedModel, AssistantModel.flash)
        XCTAssertNil(model.chatModel)
        XCTAssertFalse(model.agentConfigured)
        XCTAssertEqual(model.visionModels, [AssistantModel.flash])
        let data = Data("synthetic-preview".utf8)
        let generation = model.connectionGeneration
        model.chooseChatModel(AssistantModel.flash)
        XCTAssertEqual(model.visionTarget, AssistantModel.flash)
        await model.sendPhoto(data, question: "未授权", modelID: AssistantModel.flash, generation: generation)
        await model.sendPhoto(data, question: "旧连接", modelID: AssistantModel.flash, generation: generation - 1,
                              cloudConsent: true)
        model.chooseChatModel(AssistantModel.pro)
        XCTAssertNil(model.visionTarget)
        await model.sendPhoto(data, question: "错误目标", modelID: AssistantModel.flash, generation: generation,
                              cloudConsent: true)
        model.chooseChatModel(AssistantModel.flash)
        await model.sendPhoto(data, question: "这一次", modelID: AssistantModel.flash, generation: generation,
                              cloudConsent: true)
        await model.sendPhoto(data, question: "没有再次授权", modelID: AssistantModel.flash, generation: generation)
        let uploaded = await transport.uploads()
        XCTAssertEqual(uploaded.map(\.prompt), ["这一次"])
        XCTAssertEqual(uploaded.first?.cloud_consent, true)
        let cached = String(decoding: try Data(contentsOf: file), as: UTF8.self)
        XCTAssertFalse(cached.contains(data.base64EncodedString()))
        XCTAssertFalse(cached.contains("cloud_consent"))
        await transport.liveModels()
        try await model.synchronize()
        XCTAssertNil(model.recommendedModel)
        XCTAssertNil(model.chatModel)
        XCTAssertNil(model.visionTarget)
    }
    func testDeepSeekLocalRerankerCannotCarryConsentToPro() async throws {
        let transport = TestTransport()
        await transport.deepSeekModels()
        let (model, _) = try await makeModel(transport)
        model.chooseChatModel(AssistantModel.flash)
        let ranker = try XCTUnwrap(model.hybridTarget)
        XCTAssertEqual(ranker, "ollama/local-embedding")
        model.nextContext = .hybrid(ranker)
        model.chooseChatModel(AssistantModel.pro)
        XCTAssertEqual(model.nextContext, .regular)
        model.draft = "书会选了什么书？"
        model.nextContext = .hybrid(ranker)
        await model.send()
        let sent = await transport.requests
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.model_id, AssistantModel.pro)
        XCTAssertEqual(sent.first?.embedding_model, ranker)
        XCTAssertEqual(sent.first?.use_memory, true)
        XCTAssertEqual(model.nextContext, .regular)
        model.chooseChatModel(nil)
        try await model.synchronize()
        XCTAssertNil(model.chatModel)
    }

    func testImageTimeoutStopsOnceInsteadOfRetryingTextOrImage() async throws {
        let transport = TestTransport()
        await transport.imageModels()
        let (model, _) = try await makeModel(transport)
        model.chooseChatModel("ollama/local")
        let name = try XCTUnwrap(model.visionTarget)
        await transport.setError(.message("timeout"))
        await model.sendPhoto(Data([1]), question: "这是什么", modelID: name, generation: model.connectionGeneration)
        await model.retryPending()
        let uploads = await transport.uploads(), stops = await transport.stops(), text = await transport.requestIDs()
        XCTAssertEqual(uploads.count, 1)
        XCTAssertEqual(stops, uploads.map(\.request_id))
        XCTAssertEqual(text, [])
        XCTAssertNil(model.pending)
        await transport.setError(.http(403, "未启用看图"))
        await model.sendPhoto(Data([1]), question: "恢复问题", modelID: name, generation: model.connectionGeneration)
        XCTAssertNotNil(model.pendingError)
        model.editRejectedMessage()
        XCTAssertEqual(model.draft, "恢复问题")
    }

    func testImagePendingRestartCanOnlyStop() async throws {
        let transport = TestTransport()
        await transport.imageModels()
        let (model, file) = try await makeModel(transport)
        model.chooseChatModel("ollama/local")
        let name = try XCTUnwrap(model.visionTarget)
        await transport.holdNext()
        let bytes = Data("private-attachment".utf8)
        let sent = Task { await model.sendPhoto(bytes, question: "问题", modelID: name, generation: model.connectionGeneration) }
        for _ in 0..<100 where await transport.uploads().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let pending = try XCTUnwrap(LocalSnapshot.load(from: file)?.pending)
        XCTAssertEqual(pending.image_only, true)
        XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains(bytes.base64EncodedString()))
        model.pause()
        let (restored, _) = try await makeModel(transport, cache: file)
        await restored.retryPending()
        await transport.release()
        await sent.value
        let uploads = await transport.uploads(), stops = await transport.stops(), text = await transport.requestIDs()
        XCTAssertEqual(stops, [pending.request_id])
        XCTAssertEqual(uploads.count, 1)
        XCTAssertEqual(text, [])
        XCTAssertNil(restored.pending)
    }
    func testEventsSkipOnlyVersionsAlreadyInCache() throws {
        let event = try JSONDecoder().decode(EventPayload.self, from: Data(#"{"chat_id":"a","version":2}"#.utf8))
        XCTAssertTrue(event.needsRefresh(cachedVersion: nil))
        XCTAssertTrue(event.needsRefresh(cachedVersion: 1))
        XCTAssertFalse(event.needsRefresh(cachedVersion: 2))
        XCTAssertFalse(event.needsRefresh(cachedVersion: 3))
        let legacy = try JSONDecoder().decode(EventPayload.self, from: Data(#"{"task_id":"a"}"#.utf8))
        XCTAssertTrue(legacy.needsRefresh(cachedVersion: 3))
    }
    func testIndexOnlyAvailableForAdvertisedRecipientsAndOneTurn() async throws {
        let api = TestTransport()
        await api.indexedModels()
        let (model, _) = try await makeModel(api)
        XCTAssertTrue(model.supportsMemoryIndex)
        XCTAssertTrue(model.supportsLibraryIndex)
        XCTAssertNil(model.indexTarget)
        XCTAssertEqual(model.indexedModels, [AssistantModel.flash, "ollama/test"])
        for name in [AssistantModel.pro, "openai/test"] {
            model.chooseChatModel(name)
            XCTAssertNil(model.indexTarget)
        }
        model.chooseChatModel(AssistantModel.flash)
        let target = try XCTUnwrap(model.indexTarget)
        let index = String(repeating: "a", count: 64)
        model.nextContext = .indexed(IndexGrant(target: target, snapshot: index))
        model.draft = "收藏的茶叶叫什么"
        await model.send(narrate: true)
        XCTAssertNil(model.pending)
        XCTAssertEqual(model.nextContext, .regular)
        model.draft = "普通追问"
        await model.send()
        let requests = await api.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?.memory_index, index)
        XCTAssertEqual(requests.first?.model_id, AssistantModel.flash)
        XCTAssertEqual(requests.first?.use_memory, true)
        XCTAssertNil(requests.first?.embedding_model)
        XCTAssertNil(requests.first?.focused_memory)
        XCTAssertNil(requests.first?.temporary)
        XCTAssertNil(requests.last?.memory_index)
        XCTAssertNil(requests.last?.use_memory)
    }

    func testIndexRejectsAbandonedQuestionSessionAndStaleGrant() async throws {
        let api = TestTransport()
        await api.indexedModels()
        let (model, _) = try await makeModel(api)
        model.chooseChatModel("ollama/test")
        let target = try XCTUnwrap(model.indexTarget)
        let choice = AssistantModel.ContextChoice.indexed(IndexGrant(target: target, snapshot: String(repeating: "c", count: 64)))
        model.draft = "核对"
        model.nextContext = choice
        model.draft = " "
        XCTAssertEqual(model.nextContext, .regular)
        model.draft = "查询"
        model.nextContext = .indexed(IndexGrant(target: target, snapshot: "bad"))
        await model.send()
        XCTAssertEqual(model.nextContext, .regular)
        model.nextContext = choice
        model.selectConversation(nil)
        XCTAssertEqual(model.nextContext, .regular)
        model.nextContext = choice
        await model.send()
        XCTAssertEqual(model.draft, "查询")
        model.nextContext = choice
        model.pause()
        XCTAssertEqual(model.nextContext, .regular)
        try await model.synchronize()
        model.nextContext = choice
        await model.send()
        let requests = await api.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testIndexedRetryPreservesConsentAcrossRestartAndWaitsForCapability() async throws {
        let api = TestTransport()
        await api.indexedModels()
        let (model, file) = try await makeModel(api)
        model.chooseChatModel(AssistantModel.flash)
        let target = try XCTUnwrap(model.indexTarget)
        let index = String(repeating: "f", count: 64)
        await api.setError(.message("已断线"))
        model.nextContext = .indexed(IndexGrant(target: target, snapshot: index))
        model.draft = "上次的茶"
        await model.send()
        let original = try XCTUnwrap(model.pending)
        model.pause()
        await api.focusedModels()
        let (restored, _) = try await makeModel(api, cache: file)
        XCTAssertNil(restored.indexTarget)
        XCTAssertFalse(restored.supportsLibraryIndex)
        await restored.retryPending()
        let blocked = await api.requests
        XCTAssertEqual(blocked.count, 1)
        XCTAssertEqual(restored.pending?.memory_index, index)
        await api.indexedModels()
        try await restored.synchronize()
        await restored.retryPending()
        let retried = await api.requests
        XCTAssertEqual(retried.count, 2)
        XCTAssertTrue(retried.allSatisfy { $0.request_id == original.request_id && $0.memory_index == index })
        XCTAssertNil(restored.pending)
    }

    func testReviewedDraftCannotExpandOnEditOrRestoredLegacyCompanion() async throws {
        let api = TestTransport()
        await api.indexedModels(canSelect: true)
        let (model, file) = try await makeModel(api)
        model.chooseChatModel(AssistantModel.flash)
        let target = try XCTUnwrap(model.indexTarget)
        let snapshot = String(repeating: "c", count: 64)
        let choice = String(repeating: "b", count: 64)
        let status = MemoryIndexStatus(vector_model: "ollama/local", reranker: nil, enabled: true,
            snapshot: snapshot, corpus: String(repeating: "a", count: 64), eligible: 1, passages: 1,
            indexed: 1, stored: 1, ready: true, overflow: false, capacity: 4096, build_limit: 64, can_lookup: true)
        let lookup = try XCTUnwrap(LocalMemoryLookup("原来的问题", status: status))
        let response = LocalMemoryLookup.Result(snapshot: snapshot, semantic: true,
            excerpts: ["不应被缓存的候选原文"], choices: [choice])
        let grant = try XCTUnwrap(lookup.grant(response, indices: [0], target: target))
        model.draft = lookup.q
        model.nextContext = .indexed(grant)
        model.draft = "其他问题"
        await model.send()
        let empty = await api.requests
        XCTAssertTrue(empty.isEmpty)
        XCTAssertEqual(model.nextContext, .regular)
        model.draft = lookup.q
        model.nextContext = .indexed(grant)
        await api.setError(.message("断线"))
        await model.send()
        let request = try XCTUnwrap(model.pending)
        XCTAssertEqual(request.memory_selection, [choice])
        model.pause()
        XCTAssertFalse(String(decoding: try Data(contentsOf: file), as: UTF8.self).contains(response.excerpts[0]))
        await api.indexedModels()
        let (restored, _) = try await makeModel(api, cache: file)
        XCTAssertNotNil(restored.indexTarget)
        XCTAssertFalse(restored.supportsMemorySelection)
        await restored.retryPending()
        let blocked = await api.requests
        XCTAssertEqual(blocked.count, 1)
        XCTAssertEqual(restored.pending?.memory_selection, [choice])
        await api.indexedModels(canSelect: true)
        try await restored.synchronize()
        await restored.retryPending()
        XCTAssertNil(restored.pending)
        XCTAssertEqual(restored.nextContext, .regular)
        let retried = await api.requests
        XCTAssertEqual(retried.count, 2)
        XCTAssertTrue(retried.allSatisfy {
            $0.request_id == request.request_id && $0.memory_selection == [choice] &&
                $0.memory_index == snapshot && $0.prompt == lookup.q && $0.use_memory == true
        })
    }

    func testFocusedModeNeverAssumesConsentOrRequiresAnEmbeddingModel() async throws {
        let api = TestTransport()
        await api.focusedModels()
        let (model, _) = try await makeModel(api)
        XCTAssertNil(model.focusedTarget)
        model.chooseChatModel(AssistantModel.flash)
        XCTAssertNil(model.hybridTarget)
        XCTAssertNil(model.embeddingModel)
        let recipient = try XCTUnwrap(model.focusedTarget)
        model.nextContext = .focused(recipient)
        model.draft = "上次的问题"
        model.chooseChatModel(AssistantModel.pro)
        XCTAssertEqual(model.nextContext, .regular)
        model.nextContext = .focused(recipient)
        await model.send()
        XCTAssertEqual(model.draft, "上次的问题")
        XCTAssertEqual(model.nextContext, .regular)
        model.nextContext = .focused(AssistantModel.pro)
        model.draft = "我的储物柜编号"
        await model.send()
        XCTAssertEqual(model.nextContext, .regular)
        model.draft = "新问题"
        await model.send()
        let requests = await api.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?.model_id, AssistantModel.pro)
        XCTAssertEqual(requests.first?.use_memory, true)
        XCTAssertEqual(requests.first?.focused_memory, true)
        XCTAssertNil(requests.first?.embedding_model)
        XCTAssertNil(requests.last?.focused_memory)
        XCTAssertNil(requests.last?.use_memory)
    }

    func testFocusedConsentIsReleasedOnClearPauseOrOlderComputer() async throws {
        let api = TestTransport()
        await api.focusedModels()
        let (model, _) = try await makeModel(api)
        model.chooseChatModel(AssistantModel.flash)
        model.draft = "有资料吗"
        model.nextContext = .focused(AssistantModel.flash)
        model.draft = ""
        XCTAssertEqual(model.nextContext, .regular)
        model.nextContext = .focused(AssistantModel.flash)
        model.pause()
        XCTAssertEqual(model.nextContext, .regular)
        try await model.synchronize()
        model.nextContext = .focused(AssistantModel.flash)
        await api.deepSeekModels()
        try await model.synchronize()
        XCTAssertNil(model.focusedTarget)
        XCTAssertEqual(model.nextContext, .regular)
        let requests = await api.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testLostReceiptDoesNotDowngradeFocusedRetryToOrdinaryRecall() async throws {
        let api = TestTransport()
        await api.focusedModels()
        let (model, _) = try await makeModel(api)
        model.chooseChatModel(AssistantModel.flash)
        await api.setError(.message("响应中断"))
        model.nextContext = .focused(AssistantModel.flash)
        model.draft = "我的票号是多少"
        await model.send()
        let original = try XCTUnwrap(model.pending)
        XCTAssertEqual(original.focused_memory, true)
        await api.deepSeekModels()
        try await model.synchronize()
        await model.retryPending()
        XCTAssertEqual(model.pending?.request_id, original.request_id)
        let old = await api.requests
        XCTAssertEqual(old.count, 1)
        await api.focusedModels()
        try await model.synchronize()
        await model.retryPending()
        let retried = await api.requests
        XCTAssertEqual(retried.count, 2)
        XCTAssertTrue(retried.allSatisfy { $0.request_id == original.request_id && $0.focused_memory == true })
        XCTAssertNil(model.pending)
    }

    func testHybridConsentBindsOneQuestionToLocalModels() async throws {
        let transport = TestTransport()
        await transport.rankingModels()
        let (model, _) = try await makeModel(transport)
        model.chooseChatModel("openai/test")
        XCTAssertNil(model.hybridTarget)
        model.nextContext = .hybrid("ollama/ranker")
        model.draft = "不传给云端"
        await model.send()
        model.chooseChatModel("ollama/local")
        let target = try XCTUnwrap(model.hybridTarget)
        model.nextContext = .hybrid("ollama/old")
        await model.send()
        XCTAssertEqual(model.draft, "不传给云端")
        model.nextContext = .hybrid(target)
        await model.send()
        XCTAssertEqual(model.nextContext, .regular)
        model.draft = "普通问题"
        await model.send()
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(requests.first?.use_memory, true)
        XCTAssertEqual(requests.first?.embedding_model, "ollama/ranker")
        XCTAssertNil(requests.last?.use_memory)
        XCTAssertNil(requests.last?.embedding_model)
    }

    func testAbandoningAQuestionClearsPermissionButDoesNotOptIntoHistory() async throws {
        let transport = TestTransport()
        await transport.rankingModels()
        let (model, _) = try await makeModel(transport)
        model.chooseChatModel("ollama/local")
        let target = try XCTUnwrap(model.hybridTarget)
        for choice in [AssistantModel.ContextChoice.recall, .hybrid(target)] {
            model.nextContext = choice
            model.draft = "旧问题"
            model.draft += "补充"
            XCTAssertEqual(model.nextContext, choice)
            model.draft = " \n"
            XCTAssertEqual(model.nextContext, .regular)
            model.draft = "新问题"
            await model.send()
            model.nextContext = choice
            model.pause()
            XCTAssertEqual(model.nextContext, .regular)
            try await model.synchronize()
        }
        let requests = await transport.requests
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.allSatisfy { $0.use_memory == nil && $0.embedding_model == nil })
        model.nextContext = .temporary
        model.draft = "这次跳过"
        model.draft = ""
        model.pause()
        XCTAssertEqual(model.nextContext, .temporary)
    }

    func testLocalOnlyMemoryFlagSurvivesOfflineSnapshot() async throws {
        let transport = TestTransport()
        let (model, file) = try await makeModel(transport)
        let json = #"{"id":"first","category":"research","text":"本地参考","state":"confirmed","updated_at":"2026-12-18","version":2,"run_id":"job","local_only":true}"#
        let entry = try JSONDecoder().decode(MemoryEntry.self, from: Data(json.utf8))
        model.keepMemory([entry], generation: model.connectionGeneration)
        XCTAssertEqual(LocalSnapshot.load(from: file)?.offlineMemory?.first?.local_only, true)
    }

    func testLiveModelRequiresSelectionAndPinsUncertainMessageAcrossRestart() async throws {
        let transport = TestTransport()
        await transport.liveModels()
        let (model, file) = try await makeModel(transport)
        model.draft = "整理笔记"
        XCTAssertFalse(model.canSend)
        model.chooseChatModel("invalid")
        XCTAssertNil(model.chatModel)
        model.chooseChatModel("ollama/local")
        XCTAssertTrue(model.canSend)
        await transport.setError(.message("timeout"))
        await model.send()
        model.chooseChatModel("openai/test")
        XCTAssertEqual(model.chatModel, "ollama/local")
        model.pause()
        let (restored, _) = try await makeModel(transport, cache: file)
        XCTAssertEqual(restored.chatModel, "ollama/local")
        await restored.retryPending()
        let ids = await transport.requestModels()
        XCTAssertEqual(ids, ["ollama/local", "ollama/local"])
        restored.chooseChatModel("openai/test")
        XCTAssertNil(restored.conversation)
        XCTAssertEqual(LocalSnapshot.load(from: file)?.chatModel, "openai/test")
    }

    func testPerMessageRecallAndProtectedCache() async throws {
        let transport = TestTransport()
        await transport.liveModels()
        let (model, file) = try await makeModel(transport)
        model.chooseChatModel("ollama/local")
        model.nextContext = .recall
        for index in 1...2 {
            model.draft = "咖啡偏好 \(index)"
            await model.send()
        }
        model.nextContext = .temporary
        model.draft = "跳过"
        await model.send()
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.use_memory), [true, nil, nil])
        XCTAssertEqual(requests.map(\.temporary), [nil, nil, true])
        let entries = (0...60).map { n in
            MemoryEntry(id: String(n), category: "memory", text: "偏好", state: n == 0 ? "pending" : "confirmed",
                        updated_at: "2026-12-18", version: 1, run_id: nil)
        }
        XCTAssertNil(model.offlineMemory)
        model.keepMemory(entries, generation: model.connectionGeneration)
        XCTAssertEqual(LocalSnapshot.load(from: file)?.offlineMemory?.count, 50)
        XCTAssertEqual(model.offlineMemory?.first?.id, "1")
        model.keepMemory(nil, generation: model.connectionGeneration - 1)
        XCTAssertEqual(model.offlineMemory?.count, 50)
        model.keepMemory(nil, generation: model.connectionGeneration)
        XCTAssertNil(LocalSnapshot.load(from: file)?.offlineMemory)
    }

    func testSuccessfulSendSavesAcceptanceAndClearsOutbox() async throws {
        let transport = TestTransport()
        let (model, file) = try await makeModel(transport)
        model.draft = "你好"
        XCTAssertTrue(model.canSend)
        await model.send()
        XCTAssertNil(model.pending)
        XCTAssertEqual(model.visibleChats.last?.output, "回答")
        XCTAssertEqual(model.draft, "")
        XCTAssertEqual(LocalSnapshot.load(from: file)?.chats.count, 1)
    }
    func testUnconfirmedSendKeepsSameRequestAfterRestart() async throws {
        let transport = TestTransport()
        let (model, file) = try await makeModel(transport)
        await transport.setError(.message("Network timeout"))
        model.draft = "不能重复执行"
        await model.send()
        let original = try XCTUnwrap(model.pending?.request_id)
        XCTAssertNil(model.pendingError)
        model.pause()
        let (restored, _) = try await makeModel(transport, cache: file)
        XCTAssertEqual(restored.pending?.prompt, "不能重复执行")
        await restored.retryPending()
        let ids = await transport.requestIDs()
        XCTAssertEqual(ids, [original, original])
        XCTAssertNil(restored.pending)
    }
    func testRejectedMessageCanBeEditedButUnknownSubmissionCannot() async throws {
        let transport = TestTransport()
        let (model, _) = try await makeModel(transport)
        await transport.setError(.http(409, "模型未配置"))
        model.draft = "保留我的输入"
        await model.send()
        XCTAssertNotNil(model.pendingError)
        model.editRejectedMessage()
        XCTAssertEqual(model.draft, "保留我的输入")
        XCTAssertNil(model.pending)
        await transport.setError(.message("网络断开"))
        await model.send()
        model.editRejectedMessage()
        XCTAssertNotNil(model.pending)
    }
    func testDiskFailureDoesNotSendOrLoseDraft() async throws {
        let transport = TestTransport()
        let (model, file) = try await makeModel(transport)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        model.draft = "原始草稿"
        await model.send()
        XCTAssertEqual(model.draft, "原始草稿")
        let ids = await transport.requestIDs()
        XCTAssertTrue(ids.isEmpty)
        model.pause()
    }
    func testRejectedRetryCannotEraseEarlierUncertainExecution() async throws {
        let transport = TestTransport()
        let (model, file) = try await makeModel(transport)
        await transport.setError(.message("Accepted response may have been lost"))
        model.draft = "可能已执行"
        await model.send()
        let id = model.pending?.request_id
        model.pause()
        let (restored, _) = try await makeModel(transport, cache: file)
        await transport.setError(.http(401, "Credential revoked after original submission"))
        await restored.retryPending()
        restored.editRejectedMessage()
        XCTAssertNil(restored.pendingError)
        XCTAssertEqual(restored.pending?.request_id, id)
        XCTAssertNotNil(restored.pending)
    }
    func testSnapshotCannotEraseAcceptanceOrRegressVersion() async throws {
        let transport = TestTransport()
        let (model, _) = try await makeModel(transport)
        model.draft = "消息"
        await model.send()
        try await model.refresh() // Earlier empty snapshot must not erase accepted record.
        XCTAssertEqual(model.chats.count, 1)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(model.chats[0])) as? [String: Any])
        object["version"] = 1; object["output"] = "过期内容"
        let data = try JSONSerialization.data(withJSONObject: ["tasks": [], "chats": [object], "cursor": 1])
        await transport.setSnapshot(String(decoding: data, as: UTF8.self))
        try await model.refresh()
        XCTAssertEqual(model.chats[0].output, "回答")
    }
    func testOldConnectionAcceptanceDoesNotContaminateNewConnection() async throws {
        let transport = TestTransport()
        let (model, _) = try await makeModel(transport)
        await transport.holdNext()
        model.draft = "旧电脑消息"
        let sending = Task { await model.send() }
        for _ in 0..<100 {
            if !(await transport.requestIDs()).isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let before = await transport.requestIDs()
        XCTAssertEqual(before.count, 1)
        let config2 = ConnectionConfig(address: "https://other:4318", fingerprint: config.fingerprint, token: "other")
        try await model.connect(config2, startEvents: false)
        await transport.release()
        await sending.value
        XCTAssertTrue(model.chats.isEmpty)
        model.pause()
    }
    func testReplacementRemovesPreviousFilesAndPausesOnlyBoundBook() async throws {
        let transport = TestTransport()
        let (model, file) = try await makeModel(transport)
        let local = DayBook(url: nil)
        let oldBinding = try XCTUnwrap(model.bookBinding)
        try await local.enableMirror(binding: oldBinding)
        let lease = try await local.session(oldBinding)
        XCTAssertNotNil(lease)
        model.draft = "只在旧设备"
        await model.send()
        model.draft = "旧草稿"
        model.pause()
        XCTAssertEqual(LocalSnapshot.load(from: file)?.chats.count, 1)
        let other = ConnectionConfig(address: config.address, fingerprint: config.fingerprint, token: "another-token")
        try await model.connect(other, startEvents: false, book: local)
        XCTAssertNotEqual(model.bookBinding, oldBinding)
        XCTAssertTrue(model.chats.isEmpty)
        XCTAssertEqual(model.draft, "")
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let state = try await local.mirrorStatus()
        XCTAssertEqual(state.binding, oldBinding)
        XCTAssertFalse(state.enabled)
        let old = try XCTUnwrap(lease)
        do { _ = try await local.check(old); XCTFail("old lease valid after switch") }
        catch MirrorError.disabled {}
    }

    func testRevokeWithMissingReceiptPreservesPairThenConfirmedRevokeErasesCache() async throws {
        let transport = TestTransport()
        await transport.enableRevocation()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        var cleared = 0
        let model = AssistantModel(cacheURL: file, makeAPI: { _ in transport }, clearCredentials: { cleared += 1 },
                                   saveCredentials: { _ in XCTFail() })
        let local = DayBook(url: nil)
        try await model.connect(config, startEvents: false)
        try await model.synchronize()
        let oldGeneration = model.connectionGeneration
        try await local.enableMirror(binding: XCTUnwrap(model.bookBinding))
        model.draft = "保留到撤销确认"
        model.keepMemory([], generation: oldGeneration)
        await transport.setError(.message("lost response"))
        do { try await model.unpair(revoke: true, book: local); XCTFail("lost receipt") } catch {}
        XCTAssertEqual(cleared, 0)
        XCTAssertTrue(model.isPaired)
        XCTAssertEqual(LocalSnapshot.load(from: file)?.draft, "保留到撤销确认")
        let enabled = try await local.mirrorStatus()
        XCTAssertTrue(enabled.enabled)
        try await model.unpair(revoke: true, book: local)
        XCTAssertEqual(cleared, 1)
        model.keepMemory([], generation: oldGeneration)
        XCTAssertNil(model.offlineMemory)
        XCTAssertFalse(model.isPaired)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        XCTAssertNil(model.api)
        XCTAssertNil(model.deviceID)
        XCTAssertEqual(model.draft, "")
        let after = try await local.mirrorStatus()
        XCTAssertFalse(after.enabled)
    }

    func testFailedCredentialUpdateLeavesPriorPairAndDataIntact() async throws {
        let transport = TestTransport()
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let model = AssistantModel(cacheURL: file, makeAPI: { _ in transport },
                                   saveCredentials: { _ in throw ClientError.message("Keychain unavailable") })
        try await model.connect(config, startEvents: false)
        try await model.synchronize()
        model.draft = "旧草稿"
        let before = model.connectionGeneration
        let paired = await model.pair(address: config.address, fingerprint: config.fingerprint, code: "test")
        XCTAssertFalse(paired)
        XCTAssertEqual(model.connectionGeneration, before)
        XCTAssertEqual(model.draft, "旧草稿")
        XCTAssertTrue(model.isConnected)
        XCTAssertEqual(model.bookBinding, LocalSnapshot.binding(config))
        model.pause()
    }

    func testPairingFailureClosesTemporaryTransportAndPreservesDraft() async throws {
        let transport = TestTransport()
        let model = AssistantModel(makeAPI: { _ in transport }, saveCredentials: { _ in })
        model.draft = "草稿"
        await transport.setError(.http(401, "配对码过期"))
        let paired = await model.pair(address: config.address, fingerprint: config.fingerprint, code: "expired")
        XCTAssertFalse(paired)
        XCTAssertFalse(model.isPairing)
        XCTAssertEqual(model.draft, "草稿")
        let closed = await transport.closed
        XCTAssertEqual(closed, 1)
    }
    func testPausePersistsDraftAndDisablesSending() async throws {
        let transport = TestTransport()
        let (model, file) = try await makeModel(transport)
        model.draft = "下次接着写"
        model.pause()
        XCTAssertFalse(model.canSend)
        XCTAssertEqual(LocalSnapshot.load(from: file)?.draft, "下次接着写")
    }
    func testAcceptanceDoesNotNavigateAwayFromNewChatChosenWhileSending() async throws {
        let transport = TestTransport()
        let (model, _) = try await makeModel(transport)
        await transport.holdNext()
        model.draft = "等待接受的消息"
        let send = Task { await model.send() }
        for _ in 0..<100 {
            if !(await transport.requestIDs()).isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        model.selectConversation(nil)
        await transport.release()
        await send.value
        XCTAssertNil(model.conversation)
        XCTAssertEqual(model.chats.count, 1)
    }
    func testStopBeforeAcceptanceNeverRestartsOrStealsNewDraft() async throws {
        let transport = TestTransport()
        await transport.enableEarlyStop()
        let (model, file) = try await makeModel(transport)
        await transport.holdNext()
        model.draft = "被打断的请求"
        let first = Task { await model.send(narrate: true) }
        for _ in 0..<100 where await transport.requestIDs().isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let id = try XCTUnwrap(model.pending?.request_id)
        model.draft = "我的下一句"
        await model.interruptReply()
        let stops = await transport.stops()
        XCTAssertEqual(stops, [id])
        XCTAssertNil(model.pending)
        XCTAssertFalse(model.sending)
        XCTAssertEqual(model.draft, "我的下一句")
        await model.send(narrate: true)
        await transport.release()
        await first.value
        XCTAssertEqual(model.chats.map(\.prompt), ["我的下一句"])
        XCTAssertEqual(model.narration?.text, "回答")
        XCTAssertNotEqual(model.narration?.id, id)
        XCTAssertNil(model.error)
        model.pause()
        XCTAssertNil(model.narration)
        let (restored, _) = try await makeModel(transport, cache: file)
        XCTAssertNil(restored.narration)
    }
    func testLostResponseAndStopAreRetriedAsStopOnly() async throws {
        let transport = TestTransport()
        await transport.enableEarlyStop(fail: true)
        let (model, file) = try await makeModel(transport)
        await transport.setError(.message("Timeout"))
        model.draft = "超时消息"
        await model.send(narrate: true)
        let id = try XCTUnwrap(model.pending?.request_id)
        await model.interruptReply()
        XCTAssertTrue(model.pendingStop)
        await model.retryPending()
        model.pause()
        XCTAssertEqual(LocalSnapshot.load(from: file)?.pendingStop, true)
        await transport.enableEarlyStop()
        let (restored, _) = try await makeModel(transport, cache: file)
        XCTAssertNil(restored.pending)
        XCTAssertFalse(restored.pendingStop)
        let stops = await transport.stops()
        let submissions = await transport.requestIDs()
        XCTAssertEqual(stops, [id, id])
        XCTAssertEqual(submissions, [id])
    }
    func testSwitchingConversationCancelsNarration() async throws {
        let transport = TestTransport()
        let (model, _) = try await makeModel(transport)
        model.draft = "新回复"
        await model.send(narrate: true)
        XCTAssertEqual(model.narration?.text, "回答")
        let old = model.conversation
        model.selectConversation(nil)
        XCTAssertNil(model.narration)
        model.selectConversation(old)
        XCTAssertNil(model.narration)
    }
    func testConnectionValidationRejectsInvalidAddressAndPin() throws {
        XCTAssertThrowsError(try CompanionAPI(config: ConnectionConfig(address: "http://localhost", fingerprint: config.fingerprint, token: "")))
        XCTAssertThrowsError(try CompanionAPI(config: ConnectionConfig(address: "https://localhost/path", fingerprint: config.fingerprint, token: "")))
        XCTAssertThrowsError(try CompanionAPI(config: ConnectionConfig(address: config.address, fingerprint: "bad", token: "")))
    }
}
