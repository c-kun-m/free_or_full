import UIKit
import XCTest
@testable import PhoneAssistant

// Hold the ordinary HTTP cancellation on the phone. If the event socket
// works, the model will observe the cancelled turn before this POST leaves.
private actor DeferredCancellation: CompanionTransport {
    private let api: CompanionAPI
    private var acknowledgedEvent = false
    private var forwarded = 0
    init(_ config: ConnectionConfig) throws { api = try CompanionAPI(config: config) }
    func releaseAfterEvent() -> Bool {
        acknowledgedEvent = true
        return forwarded == 0
    }
    func sent() -> Int { forwarded }
    func get<T: Decodable & Sendable>(_ path: String, as type: T.Type) async throws -> T {
        try await api.get(path, as: type)
    }
    func put<T: Decodable & Sendable, B: Encodable & Sendable>(_ path: String, body: B, as type: T.Type) async throws -> T {
        try await api.put(path, body: body, as: type)
    }
    func post<T: Decodable & Sendable, B: Encodable & Sendable>(_ path: String, body: B, as type: T.Type) async throws -> T {
        if path.hasSuffix("/cancel") || path == "v2/chat-stops" {
            let deadline = ContinuousClock.now + .seconds(3)
            while !acknowledgedEvent && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            forwarded += 1
        }
        return try await api.post(path, body: body, as: type)
    }
    func events(after: Int, interrupt: Bool) async -> URLSessionWebSocketTask {
        await api.events(after: after, interrupt: interrupt)
    }
    func close() async { await api.close() }
}

// Installed in the temporary integration bundle only with --local-features.
@MainActor
final class LocalFeatureTests: XCTestCase {
    private struct Fixture: Decodable {
        let address, fingerprint, code: String
    }
    private struct Note: Encodable { let text: String }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw ClientError.message("本地联调等待超时") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testOnlyVisibleChartValuesAreCompared() async throws {
        for name in ["panel-a", "panel-b"] {
            let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "png"))
            let jpeg = try await PicturePipeline.shared.prepareQuestion(ChosenPhoto(data: try Data(contentsOf: url)))
            let chart = try await PicturePipeline.shared.readChart(jpeg)
            XCTAssertEqual(chart.columns.map(\.name), ["餐饮", "交通", "日用"])
            XCTAssertEqual(chart.columns.map(\.fen), [4200, name == "panel-a" ? 1800 : nil, 3000])
            XCTAssertEqual(chart.compare(0, 2), "餐饮比日用多 12 元。")
            if name == "panel-a" {
                XCTAssertEqual(chart.compare(0, 1), "餐饮比交通多 24 元。")
                XCTAssertEqual(chart.summary, "餐饮最高，为 42 元。")
            } else {
                XCTAssertEqual(chart.compare(0, 1), "交通未读到金额，无法计算精确差额。")
                XCTAssertEqual(chart.summary, "已读金额中，餐饮最高，为 42 元。")
            }
        }
    }

    func testLocalPhotoStopAndHybridMemory() async throws {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "LocalFeatures", withExtension: "json"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: file))
        guard fixture.address.hasPrefix("https://127.0.0.1:"),
              let port = UInt16(fixture.address.dropFirst("https://127.0.0.1:".count)), port > 0
        else { return XCTFail("Expected local fixture") }
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AssistantModel(cacheURL: cache, makeAPI: { try DeferredCancellation($0) }, saveCredentials: { _ in })
        defer { model.pause(); try? FileManager.default.removeItem(at: cache) }
        guard await model.pair(address: fixture.address, fingerprint: fixture.fingerprint, code: fixture.code)
        else { return XCTFail(model.error ?? "Pairing failed") }
        try await waitUntil { model.isConnected }
        let name = "ollama/pa-eye:1"
        XCTAssertNil(model.visionTarget)
        model.chooseChatModel(name)
        XCTAssertEqual(model.visionTarget, name)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 480, height: 320))
        let photo = renderer.pngData { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 480, height: 320))
            UIColor.yellow.setFill()
            context.fill(CGRect(x: 10, y: 30, width: 200, height: 180))
        }
        let jpeg = try await PicturePipeline.shared.prepareQuestion(ChosenPhoto(data: photo))
        let generation = model.connectionGeneration
        await model.sendPhoto(jpeg, question: "合成图片描述", modelID: name, generation: generation)
        try await waitUntil { model.visibleChats.last?.status == "succeeded" }
        let first = try XCTUnwrap(model.visibleChats.last)
        XCTAssertEqual(first.has_image, true)
        XCTAssertEqual(first.output, "测试图，已收到。")
        await model.sendPhoto(jpeg, question: "合成图片打断", modelID: name, generation: generation, narrate: true)
        try await waitUntil { model.narration?.text == "测试图" }
        let second = try XCTUnwrap(model.visibleChats.last)
        XCTAssertNotEqual(second.conversation_id, first.conversation_id)
        let api = try XCTUnwrap(model.api as? DeferredCancellation)
        let stopping = Task { await model.interruptReply() }
        try await waitUntil { model.visibleChats.last?.status == "cancelled" }
        XCTAssertNil(model.narration)
        let beforeHTTP = await api.releaseAfterEvent()
        XCTAssertTrue(beforeHTTP)
        let terminal = try XCTUnwrap(model.visibleChats.last)
        XCTAssertEqual(terminal.id, second.id)
        await stopping.value
        let count = await api.sent()
        XCTAssertEqual(count, 1)
        XCTAssertNil(model.error)
        XCTAssertEqual(model.visibleChats.last?.version, terminal.version)
        for item in ["最早去南门", "备用去西门", "有红茶", "可以散步", "可以停车", "午后休息"] {
            _ = try await api.post("v2/memories", body: Note(text: "茶园 " + item), as: MemoryEntry.self)
        }
        let ranker = try XCTUnwrap(model.hybridTarget)
        XCTAssertEqual(ranker, "ollama/pa-rank:1")
        model.selectConversation(nil)
        model.nextContext = .hybrid(ranker)
        model.draft = "茶园"
        await model.send()
        try await waitUntil { model.visibleChats.last?.status == "succeeded" }
        let answer = try XCTUnwrap(model.visibleChats.last)
        XCTAssertEqual(answer.output, "南门或西门")
        XCTAssertEqual(answer.recall_route, "reranked")
        XCTAssertEqual(model.nextContext, .regular)
        // This query shares no characters with the six memories.
        // The fixture returns a vector match only for the first entrance.
        model.selectConversation(nil)
        var target = try XCTUnwrap(model.indexTarget)
        var index: MemoryIndexStatus?
        func apply(_ action: IndexAction) async throws {
            try await action.perform(using: api, allowed: { model.indexTarget == target }) { index = $0 }
        }
        try await apply(.refresh)
        let initial = try XCTUnwrap(index)
        XCTAssertEqual(initial.eligible, 6)
        XCTAssertEqual(initial.stored, 0)
        try await apply(.build(initial))
        let built = try XCTUnwrap(index)
        XCTAssertEqual(built.indexed, 6)
        let lookup = try XCTUnwrap(LocalMemoryLookup("清晨从哪里进", status: built))
        let preview = try await lookup.run(using: api)
        XCTAssertTrue(preview.semantic)
        XCTAssertEqual(preview.excerpts, ["茶园 最早去南门"])
        XCTAssertEqual(model.nextContext, .regular)
        XCTAssertTrue(model.visibleChats.isEmpty)
        model.nextContext = .indexed(try XCTUnwrap(built.grant(for: target)))
        model.draft = "清晨从哪里进"
        await model.send()
        try await waitUntil { model.visibleChats.last?.status == "succeeded" }
        let semantic = try XCTUnwrap(model.visibleChats.last)
        XCTAssertEqual(semantic.output, "最早从南门入园")
        XCTAssertEqual(semantic.recall_route, "indexed_hybrid")
        XCTAssertEqual(semantic.memory_index, built.snapshot)
        XCTAssertEqual(model.nextContext, .regular)
        let evidence = try await semantic.loadIndexSources(using: api)
        XCTAssertEqual(evidence, ["茶园 最早去南门"])
        model.selectConversation(nil)
        target = try XCTUnwrap(model.indexTarget)
        let secondQuery = try XCTUnwrap(LocalMemoryLookup("茶园备用从哪里进", status: built))
        let choices = try await secondQuery.run(using: api)
        XCTAssertEqual(Array(choices.excerpts.prefix(2)), ["茶园 最早去南门", "茶园 备用去西门"])
        model.draft = secondQuery.q
        model.nextContext = .indexed(try XCTUnwrap(secondQuery.grant(choices, indices: [1], target: target)))
        await model.send()
        try await waitUntil { model.visibleChats.last?.status == "succeeded" }
        let picked = try XCTUnwrap(model.visibleChats.last)
        XCTAssertEqual(picked.output, "备用入口在西门")
        XCTAssertEqual(picked.recall_route, "indexed_selected")
        XCTAssertEqual(model.nextContext, .regular)
        let selected = try await picked.loadIndexSources(using: api)
        XCTAssertEqual(selected, ["茶园 备用去西门"])
        try await apply(.clear(built))
        XCTAssertEqual(index?.stored, 0)
        do {
            _ = try await semantic.loadIndexSources(using: api)
            XCTFail("Cleared index must not release an earlier excerpt")
        } catch ClientError.http(409, _) {}
        await model.reconnect()
        try await waitUntil { model.isConnected }
        try await model.refresh()
        XCTAssertEqual(model.chats.filter { $0.has_image == true }.count, 2)
        XCTAssertEqual(model.chats.first { $0.id == second.id }?.status, "cancelled")
        XCTAssertEqual(model.chats.first { $0.id == second.id }?.output, "测试图")
        let saved = String(decoding: try Data(contentsOf: cache), as: UTF8.self)
        XCTAssertFalse(saved.contains("茶园 最早去南门"))
        XCTAssertFalse(saved.contains("茶园 备用去西门"))
        XCTAssertFalse(saved.contains("jpeg"))
        XCTAssertFalse(saved.contains(jpeg.base64EncodedString()))
        XCTAssertLessThan(saved.utf8.count, 24 * 1024)
    }
}
