import XCTest
import UIKit
@testable import PhoneAssistant

// Only installed by check-ios-inference.py in a temporary simulator target.
// All inputs are generated here. No access to Photos, contacts or a real account.
@MainActor
final class LocalInferenceTests: XCTestCase {
    private struct Fixture: Decodable {
        let address, fingerprint, code, vision, embedding: String
    }
    private struct Note: Encodable { let text: String }

    private func until(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(105)
        while !condition() {
            guard ContinuousClock.now < end else { throw ClientError.message("本地推理没有在限时内返回") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func ms(_ start: ContinuousClock.Instant) -> Int {
        let dt = start.duration(to: .now).components
        return Int(dt.seconds)*1000 + Int(dt.attoseconds / 1_000_000_000_000_000)
    }

    private func result(_ kind: String, start: ContinuousClock.Instant, model: AssistantModel) async throws -> ChatTurnRecord {
        try await until {
            guard let turn = model.visibleChats.last else { return false }
            return !turn.isRunning || !turn.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let first = ms(start)
        try await until { model.visibleChats.last?.isRunning == false }
        let turn = try XCTUnwrap(model.visibleChats.last)
        print("iOS inference \(kind) firstMs=\(first) completeMs=\(ms(start)) status=\(turn.status) route=\(turn.recall_route ?? "none")")
        XCTAssertEqual(turn.status, "succeeded")
        return turn
    }

    func testLocalModelImageRecallAndStop() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "LocalInference", withExtension: "json"))
        let info = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        guard info.address.hasPrefix("https://127.0.0.1:"),
              let port = UInt16(info.address.dropFirst("https://127.0.0.1:".count)), port > 0,
              info.vision.hasPrefix("ollama/"), info.embedding.hasPrefix("ollama/")
        else { return XCTFail("Expected local models and an isolated test server") }
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AssistantModel(cacheURL: cache, saveCredentials: { _ in })
        defer { model.pause(); try? FileManager.default.removeItem(at: cache) }
        guard await model.pair(address: info.address, fingerprint: info.fingerprint, code: info.code)
        else { return XCTFail("Test pairing failed") }
        try await until { model.isConnected }
        model.chooseChatModel(info.vision)
        XCTAssertEqual(model.visionTarget, info.vision)
        XCTAssertEqual(model.hybridTarget, info.embedding)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 480), format: format).pngData { context in
            UIColor(red: 14/255, green: 85/255, blue: 154/255, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 640, height: 480))
            UIColor.white.setFill()
            context.fill(CGRect(x: 110, y: 66, width: 136, height: 136))
            context.fill(CGRect(x: 394, y: 66, width: 136, height: 136))
        }
        let data = try await PicturePipeline.shared.prepareQuestion(ChosenPhoto(data: photo))
        let start = ContinuousClock.now
        await model.sendPhoto(data, question: "图中白色方块有几个？只回答一个阿拉伯数字。", modelID: info.vision,
                              generation: model.connectionGeneration)
        let image = try await result("count", start: start, model: model)
        XCTAssertEqual(image.output.trimmingCharacters(in: .whitespacesAndNewlines), "2")
        XCTAssertTrue(image.has_image == true)
        let api = try XCTUnwrap(model.api)
        for fact in ["本期选书是《晴港》。", "本月照常举行。", "周末开放。", "提供茶点。", "可以带朋友。", "安排自由讨论。"] {
            _ = try await api.post("v2/memories", body: Note(text: "鹿鸣书会" + fact), as: MemoryEntry.self)
        }
        model.selectConversation(nil)
        model.nextContext = .hybrid(info.embedding)
        model.draft = "鹿鸣书会这次读哪本书？只答书名。"
        let memoryStart = ContinuousClock.now
        await model.send()
        let memory = try await result("book", start: memoryStart, model: model)
        XCTAssertEqual(memory.recall_route, "reranked")
        XCTAssertTrue(["晴港","《晴港》"].contains(memory.output.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertEqual(model.nextContext, .regular)
        model.selectConversation(nil)
        model.draft = "写一个三百字的故事，讲一只在雨天迷路的小猫。"
        await model.send(narrate: true)
        try await until { model.narration?.text.isEmpty == false || model.visibleChats.last?.isRunning == false }
        let writing = try XCTUnwrap(model.visibleChats.last)
        XCTAssertTrue(writing.isRunning)
        let stopStart = ContinuousClock.now
        await model.interruptReply()
        XCTAssertNil(model.narration)
        try await until { model.visibleChats.last?.isRunning == false }
        let stopped = try XCTUnwrap(model.visibleChats.last)
        print("iOS inference afterText stopMs=\(ms(stopStart)) status=\(stopped.status)")
        XCTAssertEqual(stopped.status, "cancelled")
        XCTAssertFalse(stopped.output.isEmpty)
        await model.reconnect()
        try await until { model.isConnected }
        try await model.refresh()
        XCTAssertEqual(model.chats.count, 3)
        XCTAssertEqual(model.chats.first { $0.id == writing.id }?.output, stopped.output)
        XCTAssertFalse(String(decoding: try Data(contentsOf: cache), as: UTF8.self).contains(data.base64EncodedString()))
    }
}
