import Foundation

struct IndexTarget: Equatable, Hashable, Identifiable, Sendable {
    let model: String
    let generation: Int
    let selection: Int
    let epoch: Int
    var id: Self { self }
}

struct IndexGrant: Equatable, Sendable {
    let target: IndexTarget
    let snapshot: String
    var selection: Selection? = nil

    struct Selection: Equatable, Sendable {
        let lookup: LocalMemoryLookup
        let choices: [String]

        static func valid(_ choices: [String]) -> Bool {
            (1...4).contains(choices.count) && Set(choices).count == choices.count &&
                choices.allSatisfy(MemoryIndexStatus.validToken)
        }
    }

    func permits(_ current: IndexTarget?, draft: String, supportsSelection: Bool) -> Bool {
        guard target == current, MemoryIndexStatus.validToken(snapshot) else { return false }
        guard let selection else { return true }
        return supportsSelection && selection.lookup.snapshot == snapshot &&
            selection.lookup.matches(draft) && Selection.valid(selection.choices)
    }
}

struct RecallSource: Codable, Equatable, Sendable {
    let id: String
    let version: Int
    let part: Int
}

struct MemoryIndexStatus: Decodable, Equatable, Sendable {
    let vector_model: String?
    let reranker: String?
    let enabled: Bool
    let snapshot: String
    let corpus: String
    let eligible: Int
    let passages: Int
    let indexed: Int
    let stored: Int
    let ready: Bool
    let overflow: Bool
    let capacity: Int
    let build_limit: Int
    let can_lookup: Bool?

    static let maxBatches = 4

    static func validToken(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private var validModels: Bool {
        guard enabled else { return vector_model == nil && reranker == nil }
        if vector_model == "local/bge-small-zh-v1.5" { return reranker == "local/bge-reranker-v2-m3-int8" }
        guard let name = vector_model, reranker == nil, name.hasPrefix("ollama/") else { return false }
        let tag = String(name.dropFirst(7)).lowercased()
        return tag.range(of: #"^[a-z0-9][a-z0-9._:/-]{0,99}\z"#, options: .regularExpression) != nil &&
            !tag.contains("cloud") && !tag.contains("..") && !tag.hasPrefix("sk-")
    }

    var valid: Bool {
        guard Self.validToken(snapshot), Self.validToken(corpus), snapshot != corpus, validModels,
              (1...4096).contains(capacity), (1...64).contains(build_limit),
              (0...capacity).contains(stored), (0...stored).contains(indexed),
              (0...(capacity + 1)).contains(eligible), passages >= eligible,
              (passages == 0) == (eligible == 0), indexed <= passages,
              overflow == (passages > capacity), (enabled && !overflow) || indexed == 0 else { return false }
        return ready == (enabled && !overflow && passages > 0 && indexed == passages) && (can_lookup != true || ready)
    }

    var canBuild: Bool { valid && enabled && !overflow && passages > 0 }

    func grant(for target: IndexTarget) -> IndexGrant? {
        guard valid && ready else { return nil }
        return IndexGrant(target: target, snapshot: snapshot)
    }

    // A build response is also the consent token for its successor. Never
    // continue after a model, source, size or unexpected progress change.
    func canContinue(after previous: Self) -> Bool {
        canBuild && previous.canBuild && !ready && !previous.ready &&
            corpus == previous.corpus && vector_model == previous.vector_model && reranker == previous.reranker &&
            capacity == previous.capacity && build_limit == previous.build_limit &&
            eligible == previous.eligible && passages == previous.passages &&
            snapshot != previous.snapshot && indexed == previous.indexed + build_limit
    }
}

struct LocalMemoryLookup: Encodable, Identifiable, Sendable, Equatable {
    let q: String
    let snapshot: String
    var id: String { snapshot }

    init?(_ question: String, status: MemoryIndexStatus) {
        let cleaned = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard status.valid, status.ready, status.can_lookup == true, !cleaned.isEmpty,
              cleaned.unicodeScalars.count <= 384, !cleaned.utf8.contains(0) else { return nil }
        self.q = cleaned
        self.snapshot = status.snapshot
    }

    struct Result: Decodable, Sendable {
        let snapshot: String
        let semantic: Bool
        let excerpts: [String]
        let choices: [String]?
        var positions: [Position]?

        var valid: Bool {
            guard excerpts.count <= 4, Set(excerpts).count == excerpts.count,
                  excerpts.allSatisfy({
                      (1...240).contains($0.unicodeScalars.count) && !$0.allSatisfy(\.isWhitespace)
                  }) else { return false }
            if let positions {
                guard choices != nil, !positions.isEmpty, positions.count == excerpts.count,
                      positions.allSatisfy(\.valid) else { return false }
            }
            guard let choices else { return true } // A read-only companion.
            return choices.count == excerpts.count && IndexGrant.Selection.valid(choices)
        }
    }

    struct Position: Decodable, Equatable, Sendable {
        let part: Int
        let count: Int
        var valid: Bool { (1...4096).contains(count) && (0..<count).contains(part) }
    }

    /// Move inside a single note. The previous excerpt is replaced, never
    /// concatenated or silently added to an existing choice.
    struct Page: Equatable, Sendable {
        let id = UUID()
        let lookup: LocalMemoryLookup
        let index: Int
        let step: Int
        let from: String
        let destination: Position

        init?(_ lookup: LocalMemoryLookup, in result: Result, index: Int, step: Int) {
            guard step == -1 || step == 1, result.valid, result.snapshot == lookup.snapshot,
                  let positions = result.positions, let choices = result.choices,
                  positions.indices.contains(index) else { return nil }
            let pos = positions[index]
            let next = Position(part: pos.part + step, count: pos.count)
            guard next.valid else { return nil }
            self.lookup = lookup
            self.index = index
            self.step = step
            self.from = choices[index]
            self.destination = next
        }

        private struct Request: Encodable, Sendable {
            let snapshot: String
            let q: String
            let from: String
            let step: Int
        }

        private struct Reply: Decodable, Sendable {
            let snapshot: String
            let from: String
            let choice: String
            let excerpt: String
            let position: Position
        }

        func run(in result: Result, using api: any CompanionTransport) async throws -> Result {
            let invalid = ClientError.message("原文片段已变化或不完整，请重新查找。")
            guard let current = Page(lookup, in: result, index: index, step: step),
                  current.from == from, current.destination == destination,
                  var choices = result.choices, var positions = result.positions else { throw invalid }
            try Task.checkCancellation()
            let body = Request(snapshot: lookup.snapshot, q: lookup.q, from: from, step: step)
            let page = try await api.post("v2/memory-index/neighbor", body: body, as: Reply.self)
            try Task.checkCancellation()
            guard page.snapshot == lookup.snapshot, page.from == from, page.position == destination,
                  page.choice != from else { throw invalid }
            var excerpts = result.excerpts
            excerpts[index] = page.excerpt
            choices[index] = page.choice
            positions[index] = page.position
            let next = Result(snapshot: result.snapshot, semantic: result.semantic,
                              excerpts: excerpts, choices: choices, positions: positions)
            guard next.valid else { throw invalid }
            return next
        }
    }

    func matches(_ draft: String) -> Bool {
        q.utf8.elementsEqual(draft.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
    }

    // An index in a scrolling list can now represent a different passage.
    // Bind consent to the exact choices and preserve their display order.
    func grant(_ result: Result, choosing keys: Set<String>, target: IndexTarget) -> IndexGrant? {
        guard let choices = result.choices, !keys.isEmpty, keys.isSubset(of: Set(choices)) else { return nil }
        let rows = Set(choices.indices.filter { keys.contains(choices[$0]) })
        return grant(result, indices: rows, target: target)
    }

    func grant(_ result: Result, indices: Set<Int>, target: IndexTarget) -> IndexGrant? {
        guard result.valid, snapshot == result.snapshot, let choices = result.choices,
              !indices.isEmpty, indices.allSatisfy(choices.indices.contains) else { return nil }
        return IndexGrant(target: target, snapshot: snapshot,
                          selection: .init(lookup: self, choices: indices.sorted().map { choices[$0] }))
    }

    func run(using api: any CompanionTransport) async throws -> Result {
        try Task.checkCancellation()
        let result = try await api.post("v2/memory-index/lookup", body: self, as: Result.self)
        try Task.checkCancellation()
        guard result.snapshot == snapshot, result.valid else {
            throw ClientError.message("电脑返回的候选片段无效，请重新核对索引。")
        }
        return result
    }
}

enum IndexAction: Equatable, Sendable {
    case refresh
    case build(MemoryIndexStatus)
    case clear(MemoryIndexStatus)

    private struct Authorization: Encodable, Sendable { let snapshot: String }

    @MainActor
    func perform(using api: any CompanionTransport, allowed: () -> Bool,
                 progress: (MemoryIndexStatus) -> Void) async throws {
        let endpoint = "v2/memory-index"
        let invalid = ClientError.message("电脑返回的索引状态不完整，请刷新后再试。")
        func check() throws {
            try Task.checkCancellation()
            guard allowed() else { throw CancellationError() }
        }
        try check()
        switch self {
        case .refresh:
            let next = try await api.get(endpoint, as: MemoryIndexStatus.self)
            try check()
            guard next.valid else { throw invalid }
            progress(next)
        case .clear(let status):
            guard status.valid, status.stored > 0 else { throw invalid }
            let next = try await api.post(endpoint + "/clear", body: Authorization(snapshot: status.snapshot),
                                          as: MemoryIndexStatus.self)
            try check()
            guard next.valid, next.stored == 0, next.snapshot != status.snapshot else { throw invalid }
            progress(next)
        case .build(var current):
            guard current.canBuild else { throw invalid }
            for _ in 0..<MemoryIndexStatus.maxBatches {
                try check()
                let next = try await api.post(endpoint + "/build", body: Authorization(snapshot: current.snapshot),
                                              as: MemoryIndexStatus.self)
                try check()
                guard next.valid else { throw invalid }
                progress(next)
                guard next.corpus == current.corpus, next.vector_model == current.vector_model,
                      next.reranker == current.reranker else {
                    throw ClientError.message("记忆或检索模型已变化，已停止后续批次。请刷新后重新确认。")
                }
                if next.ready { return }
                guard next.canContinue(after: current) else {
                    throw ClientError.message("索引进度发生变化，已暂停。请刷新后核对。")
                }
                current = next
            }
        }
    }
}

extension ChatTurnRecord {
    var indexReferences: [RecallSource]? {
        guard status == "succeeded", has_image != true, UUID(uuidString: id) != nil,
              let token = memory_index, MemoryIndexStatus.validToken(token),
              ["indexed_reranked", "indexed_hybrid", "indexed_fallback", "indexed_selected"].contains(recall_route ?? ""),
              let refs = recall_sources, (1...4).contains(refs.count),
              refs.allSatisfy({ UUID(uuidString: $0.id) != nil && $0.version > 0 && (0..<4096).contains($0.part) }),
              Set(refs.map { $0.id.lowercased() }).count == refs.count else { return nil }
        if recall_route == "indexed_selected" {
            guard let selected = memory_selection, IndexGrant.Selection.valid(selected),
                  selected.count == refs.count else { return nil }
        } else if memory_selection != nil { return nil }
        return refs
    }

    func loadIndexSources(using api: any CompanionTransport) async throws -> [String] {
        let invalid = ClientError.message("无法核对原始片段，请刷新聊天记录。")
        guard let refs = indexReferences else { throw invalid }
        try Task.checkCancellation()
        let texts = try await api.get("v2/memory-index/sources/" + id, as: [String].self)
        try Task.checkCancellation()
        guard texts.count == refs.count, texts.allSatisfy({
            (1...240).contains($0.unicodeScalars.count) && !$0.allSatisfy(\.isWhitespace)
        }) else { throw invalid }
        return texts
    }

    var recallDescription: String? {
        switch recall_route {
        case "focused": return "已按关键词精简记忆"
        case "focused_empty": return "精简检索未找到明确匹配的记忆"
        case "reranked": return "已用本地模型重排记忆"
        case "fallback": return "重排不可用，已按关键词检索"
        case "indexed_reranked": return "混合检索 · 已用电脑本地模型重排"
        case "indexed_hybrid": return "混合检索 · 关键词与语义"
        case "indexed_fallback": return "语义检索不可用，本次只查了关键词"
        case "indexed_selected": return "本次记忆仅使用手动选中的原文"
        case "indexed_reranked_empty", "indexed_hybrid_empty": return "混合检索未找到足够相关的记忆"
        case "indexed_fallback_empty": return "语义检索不可用，关键词也未找到明确匹配"
        case "indexed_empty": return "本次没有可检索的记忆"
        case nil: return nil
        default: return "本次仅需关键词检索"
        }
    }
}
