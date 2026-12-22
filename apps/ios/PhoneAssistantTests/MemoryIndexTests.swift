import XCTest
@testable import PhoneAssistant

private actor IndexTransport: CompanionTransport {
    private var replies: [Data]
    private var expected: [String] = []
    private var requests: [String] = []
    init(_ replies: [String]) { self.replies = replies.map { Data($0.utf8) } }

    func trace() -> [String] { requests }
    func authorizations() -> [String] { expected }
    private func read<T: Decodable>(_ path: String, _ type: T.Type) throws -> T {
        requests.append(path)
        guard !replies.isEmpty else { throw ClientError.message("unexpected request") }
        return try JSONDecoder().decode(type, from: replies.removeFirst())
    }
    func get<T: Decodable & Sendable>(_ path: String, as: T.Type) async throws -> T {
        try read(path, T.self)
    }
    func post<T: Decodable & Sendable, B: Encodable & Sendable>(_ path: String, body: B, as: T.Type) async throws -> T {
        let data = try JSONEncoder().encode(body)
        if path == "v2/memory-index/neighbor" {
            guard let args = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  args.count == 4, args["q"] as? String == "口味", args["step"] as? Int == 1,
                  args["from"] as? String == String(repeating: "2", count: 64),
                  let snapshot = args["snapshot"] as? String else { throw ClientError.message("invalid page") }
            expected.append(snapshot)
            return try read(path, T.self)
        }
        let auth = try JSONDecoder().decode([String: String].self, from: data)
        let lookup = path == "v2/memory-index/lookup" && auth.count == 2 && auth["q"] == "口味"
        guard lookup || auth.count == 1, let snapshot = auth["snapshot"] else { throw ClientError.message("unexpected payload") }
        expected.append(snapshot)
        return try read(path, T.self)
    }
    func put<T: Decodable & Sendable, B: Encodable & Sendable>(_ path: String, body: B, as: T.Type) async throws -> T {
        throw ClientError.message("unexpected PUT")
    }
    func events(after: Int, interrupt: Bool) async -> URLSessionWebSocketTask {
        URLSession.shared.webSocketTask(with: URL(string: "wss://localhost")!)
    }
    func close() {}
}

@MainActor
final class MemoryIndexTests: XCTestCase {
    private func token(_ value: String) -> String { String(repeating: value, count: 64) }

    private func status(_ key: String, count: Int = 0, total: Int = 285, corpus: String = "a") -> String {
        let ready = total > 0 && count == total
        return """
        {"vector_model":"local/bge-small-zh-v1.5","reranker":"local/bge-reranker-v2-m3-int8",
        "enabled":true,"snapshot":"\(token(key))","corpus":"\(token(corpus))","eligible":\(total),"passages":\(total),
        "indexed":\(count),"stored":\(count),"ready":\(ready),"overflow":false,"capacity":4096,"build_limit":64}
        """
    }
    private func decode(_ json: String) throws -> MemoryIndexStatus {
        try JSONDecoder().decode(MemoryIndexStatus.self, from: Data(json.utf8))
    }

    func testReadyRequiresFullCoverageAndRecognizedModel() throws {
        let target = IndexTarget(model: "ollama/answer", generation: 0, selection: 1, epoch: 1)
        let partial = try decode(status("1", count: 64))
        XCTAssertTrue(partial.canBuild)
        XCTAssertNil(partial.grant(for: target))
        let empty = try decode(status("2", total: 0))
        XCTAssertTrue(empty.valid)
        XCTAssertFalse(empty.canBuild)
        let good = status("3", count: 285)
        XCTAssertEqual(try decode(good).grant(for: target)?.snapshot, token("3"))
        let local = good.replacingOccurrences(
            of: #""local/bge-small-zh-v1.5","reranker":"local/bge-reranker-v2-m3-int8""#, with: #""ollama/bge-m3:latest""#)
        XCTAssertEqual(try decode(local).vector_model, "ollama/bge-m3:latest")
        XCTAssertTrue(try decode(local).valid)
        let off = local.replacingOccurrences(of: #""vector_model":"ollama/bge-m3:latest","#, with: "")
            .replacingOccurrences(of: #""indexed":285"#, with: #""indexed":0"#)
            .replacingOccurrences(of: "true", with: "false")
        XCTAssertTrue(try decode(off).valid)
        XCTAssertFalse(try decode(off).canBuild)
        for (from, to) in [(token("3"), "x"), (token("a"), token("3")), ("latest", "cloud"),
                           ("ollama/", "https://"), (#""indexed":285"#, #""indexed":284"#),
                           ("4096", "8096"), (#""build_limit":64"#, #""build_limit":65"#)] {
            let bad = try decode(local.replacingOccurrences(of: from, with: to))
            XCTAssertFalse(bad.valid, from)
            XCTAssertNil(bad.grant(for: target))
        }
    }

    func testBuildUsesOnlyFreshTokensAndStopsAtBatchLimit() async throws {
        let api = IndexTransport([status("0"), status("1", count: 64), status("2", count: 128),
                                  status("3", count: 192), status("4", count: 256), status("5", count: 285), status("6")])
        var states: [MemoryIndexStatus] = []
        func perform(_ action: IndexAction) async throws {
            try await action.perform(using: api, allowed: { true }) { states.append($0) }
        }
        try await perform(.refresh)
        try await perform(.build(try XCTUnwrap(states.last)))
        XCTAssertEqual(states.map(\.indexed), [0, 64, 128, 192, 256])
        try await perform(.build(try XCTUnwrap(states.last)))
        XCTAssertEqual(states.last?.ready, true)
        try await perform(.clear(try XCTUnwrap(states.last)))
        XCTAssertEqual(states.last?.stored, 0)
        let seen = await api.authorizations()
        XCTAssertEqual(seen, (0...5).map { token(String($0)) })
        let trace = await api.trace()
        XCTAssertEqual(trace, ["v2/memory-index"] + Array(repeating: "v2/memory-index/build", count: 5) + ["v2/memory-index/clear"])
    }

    func testStopsOnNewCorpusOrPermissionLossOrNoProgress() async throws {
        let start = try decode(status("0"))
        for (raw, revoke) in [(status("1", count: 64, corpus: "b"), false), (status("0"), false),
                              (status("1", count: 65), false), (status("1", count: 64), true)] {
            let api = IndexTransport([raw, status("2", count: 128)])
            var allowed = true
            do {
                try await IndexAction.build(start).perform(using: api, allowed: { allowed }) { _ in allowed = !revoke }
                XCTFail("unexpected continuation")
            } catch {
                XCTAssertEqual(error is CancellationError, revoke)
            }
            let calls = await api.trace()
            XCTAssertEqual(calls, ["v2/memory-index/build"])
        }
    }

    func testManualLookupRequiresCapabilityAndRejectsStaleOrCorruptedText() async throws {
        let raw = status("1", count: 285)
        XCTAssertNil(LocalMemoryLookup("口味", status: try decode(raw)))
        let enabled = try decode(raw.replacingOccurrences(of: #""ready":true"#, with: #""ready":true,"can_lookup":true"#))
        for invalid in ["  ", "x\u{0}", String(repeating: "字", count: 385)] {
            XCTAssertNil(LocalMemoryLookup(invalid, status: enabled))
        }
        let lookup = try XCTUnwrap(LocalMemoryLookup("  口味  ", status: enabled))
        let response = """
        {"snapshot":"\(token("1"))","semantic":true,"excerpts":["三分糖"]}
        """
        let api = IndexTransport([response, response.replacingOccurrences(of: token("1"), with: token("2")),
                                  response.replacingOccurrences(of: "三分糖", with: #"三分糖","三分糖"#)])
        let good = try await lookup.run(using: api)
        XCTAssertEqual(good.excerpts, ["三分糖"])
        for _ in 0..<2 {
            do { _ = try await lookup.run(using: api); XCTFail("invalid response") } catch {}
        }
        let paths = await api.trace()
        XCTAssertEqual(paths, Array(repeating: "v2/memory-index/lookup", count: 3))
    }

    func testPageChangesOnlyReviewedSlotAndKeepsScope() async throws {
        let raw = status("1", count: 285)
        let enabled = try decode(raw.replacingOccurrences(of: #""ready":true"#, with: #""ready":true,"can_lookup":true"#))
        let lookup = try XCTUnwrap(LocalMemoryLookup("口味", status: enabled))
        let menu = LocalMemoryLookup.Result(snapshot: enabled.snapshot, semantic: true, excerpts: ["前文", "另一条"],
                                             choices: [token("2"), token("3")],
                                             positions: [.init(part: 0, count: 2), .init(part: 0, count: 1)])
        let page = try XCTUnwrap(LocalMemoryLookup.Page(lookup, in: menu, index: 0, step: 1))
        let reply = """
        {"snapshot":"\(token("1"))","from":"\(token("2"))","choice":"\(token("4"))",
         "excerpt":"后文","position":{"part":1,"count":2}}
        """
        let api = IndexTransport([reply])
        let next = try await page.run(in: menu, using: api)
        XCTAssertEqual(next.excerpts, ["后文", "另一条"])
        XCTAssertEqual(next.choices, [token("4"), token("3")])
        XCTAssertEqual(menu.excerpts, ["前文", "另一条"])
        XCTAssertEqual(next.positions?[0].part, 1)
        XCTAssertNil(LocalMemoryLookup.Page(lookup, in: next, index: 0, step: 1))
        XCTAssertNotNil(LocalMemoryLookup.Page(lookup, in: next, index: 0, step: -1))
        let target = IndexTarget(model: "ollama/answer", generation: 1, selection: 2, epoch: 3)
        XCTAssertEqual(lookup.grant(next, indices: [0], target: target)?.selection?.choices, [token("4")])
        XCTAssertNil(lookup.grant(next, choosing: [token("2")], target: target))
        XCTAssertNil(lookup.grant(next, choosing: [token("2"), token("3")], target: target))
        XCTAssertNil(lookup.grant(next, choosing: [], target: target))
        XCTAssertEqual(lookup.grant(next, choosing: [token("3")], target: target)?.selection?.choices, [token("3")])
        XCTAssertEqual(lookup.grant(next, choosing: [token("3"), token("4")], target: target)?.selection?.choices,
                       [token("4"), token("3")])
        do { _ = try await page.run(in: next, using: api); XCTFail("reused old page") } catch {}
        let trace = await api.trace()
        XCTAssertEqual(trace, ["v2/memory-index/neighbor"])
        let snapshots = await api.authorizations()
        XCTAssertEqual(snapshots, [enabled.snapshot])
        for (key, value) in [(token("1"), token("5")), (token("2"), token("3")), (token("4"), token("2")),
                             (token("4"), token("3")), (token("4"), "x"), ("后文", "另一条"), ("后文", ""),
                             ("后文", String(repeating: "文", count: 241)), (#""part":1"#, #""part":0"#),
                             (#""count":2"#, #""count":4"#)] {
            let wrong = IndexTransport([reply.replacingOccurrences(of: key, with: value)])
            do { _ = try await page.run(in: menu, using: wrong); XCTFail("accepted invalid page") } catch {}
            let seen = await wrong.trace()
            XCTAssertEqual(seen.count, 1)
        }
    }

    func testNoPageForOldServerMalformedOffsetsOrOutsideSource() throws {
        let raw = status("1", count: 285)
        let enabled = try decode(raw.replacingOccurrences(of: #""ready":true"#, with: #""ready":true,"can_lookup":true"#))
        let lookup = try XCTUnwrap(LocalMemoryLookup("口味", status: enabled))
        var menu = LocalMemoryLookup.Result(snapshot: enabled.snapshot, semantic: false, excerpts: ["一段"],
                                             choices: [token("2")])
        XCTAssertTrue(menu.valid)
        XCTAssertNil(LocalMemoryLookup.Page(lookup, in: menu, index: 0, step: 1))
        for (part, count) in [(-1, 2), (.max, 2), (0, 0), (0, -1), (2, 2), (0, 4097)] {
            menu.positions = [.init(part: part, count: count)]
            XCTAssertFalse(menu.valid)
            XCTAssertNil(LocalMemoryLookup.Page(lookup, in: menu, index: 0, step: 1))
        }
        menu.positions = []
        XCTAssertFalse(menu.valid)
        menu.positions = [.init(part: 0, count: 2)]
        XCTAssertTrue(menu.valid)
        for (row, delta) in [(-1, 1), (1, 1), (0, -1), (0, 0), (0, 2), (0, .max)] {
            XCTAssertNil(LocalMemoryLookup.Page(lookup, in: menu, index: row, step: delta))
        }
    }

    func testReviewedChoicesRequireAlignmentScopeAndMatchingDraft() throws {
        let target = IndexTarget(model: "ollama/answer", generation: 1, selection: 2, epoch: 3)
        let raw = status("1", count: 285)
        let enabled = try decode(raw.replacingOccurrences(of: #""ready":true"#, with: #""ready":true,"can_lookup":true"#))
        let lookup = try XCTUnwrap(LocalMemoryLookup("三月行程", status: enabled))
        func reply(_ choices: [String]?) -> LocalMemoryLookup.Result {
            .init(snapshot: enabled.snapshot, semantic: true, excerpts: ["登山", "坐船", "逛书店"], choices: choices)
        }
        let good = reply([token("2"), token("3"), token("4")])
        let picked = try XCTUnwrap(lookup.grant(good, indices: [2, 0], target: target))
        XCTAssertEqual(picked.selection?.choices, [token("2"), token("4")])
        XCTAssertTrue(picked.permits(target, draft: " 三月行程 ", supportsSelection: true))
        XCTAssertFalse(picked.permits(target, draft: "其他问题", supportsSelection: true))
        XCTAssertFalse(picked.permits(nil, draft: lookup.q, supportsSelection: true))
        XCTAssertFalse(picked.permits(target, draft: lookup.q, supportsSelection: false))
        XCTAssertNil(lookup.grant(good, indices: [], target: target))
        XCTAssertNil(lookup.grant(good, indices: [-1, 1], target: target))
        XCTAssertNil(lookup.grant(good, indices: [3], target: target))
        XCTAssertNil(lookup.grant(reply(nil), indices: [0], target: target))
        for invalid in [[], ["a"], [token("2"), token("3")], [token("2"), token("3"), "a"],
                        [token("2"), token("3"), token("2")]] {
            XCTAssertFalse(reply(invalid).valid)
        }
        var turn = ChatTurnRecord(id: UUID().uuidString, request_id: "req", conversation_id: "test",
                                  prompt: "question", output: "answer", status: "succeeded", error: nil, task_ids: [],
                                  created_at: "", version: 2, recall_route: "indexed_selected", memory_index: enabled.snapshot,
                                  recall_sources: [.init(id: UUID().uuidString, version: 1, part: 2)])
        XCTAssertNil(turn.indexReferences)
        turn.memory_selection = [token("2")]
        XCTAssertEqual(turn.indexReferences?.count, 1)
        turn.memory_selection = [token("2"), token("3")]
        XCTAssertNil(turn.indexReferences)
        turn.recall_route = "indexed_hybrid"
        XCTAssertNil(turn.indexReferences)
    }

    func testSourcesRequireCompletedTurnAndUnambiguousCoordinates() async throws {
        let id = UUID().uuidString
        let ref = RecallSource(id: UUID().uuidString, version: 1, part: 2)
        var turn = ChatTurnRecord(id: id, request_id: "req", conversation_id: "test", prompt: "question",
                                  output: "answer", status: "succeeded", error: nil, task_ids: [], created_at: "", version: 2,
                                  recall_route: "indexed_reranked", memory_index: token("3"), recall_sources: [ref])
        let api = IndexTransport([#"["原文"]"#, #"["材料一","材料二"]"#, "[\"" + String(repeating: "长", count: 241) + "\"]"])
        let excerpts = try await turn.loadIndexSources(using: api)
        XCTAssertEqual(excerpts, ["原文"])
        for _ in 0..<2 {
            do { _ = try await turn.loadIndexSources(using: api); XCTFail("invalid response") } catch {}
        }
        turn.recall_sources = [ref, ref]
        XCTAssertNil(turn.indexReferences)
        turn.recall_sources = [ref]
        turn.recall_route = "indexed_fallback_empty"
        XCTAssertNil(turn.indexReferences)
        XCTAssertTrue(turn.recallDescription?.contains("关键词") == true)
        do { _ = try await turn.loadIndexSources(using: api); XCTFail("invalid request") } catch {}
        let paths = await api.trace()
        XCTAssertEqual(paths, Array(repeating: "v2/memory-index/sources/" + id, count: 3))
        let serialized = String(decoding: try JSONEncoder().encode(turn), as: UTF8.self)
        XCTAssertFalse(serialized.contains("原文"))
    }
}
