import Foundation

struct StewardGoal: Decodable, Identifiable, Sendable {
    struct Step: Decodable, Identifiable, Sendable {
        struct Source: Decodable, Sendable {
            let title: String
            let url, excerpt: String?
        }
        let number, attempts: Int
        let question, state: String
        let result, model: String?
        let finished_ms: Int64?
        let sources: [Source]?
        var id: Int { number }
    }
    let id, title, method, state: String
    let criterion, origin, reason: String?
    let version, completed, priority, attempts: Int
    let steps: [Step]
    let automatic: Bool
    let expires_ms: Int64
    let updated_ms: Int64
    var expires: Date { Date(timeIntervalSince1970: Double(expires_ms) / 1000) }
    var finished: Bool { ["done","cancelled"].contains(state) }
    var expired: Bool { !finished && expires <= Date() }
    var status: String {
        if expired { return "已到期" }
        if state == "ready" && automatic { return "已授权定时推进" }
        return ["ready": "待推进", "proposed": "待确认", "held": "待核对", "running": "进行中",
                "done": "已完成", "paused": "已暂停", "cancelled": "已结束"][state] ?? state
    }
    var symbol: String {
        if expired { return "clock.badge.exclamationmark" }
        return ["proposed": "lightbulb", "held": "exclamationmark.circle", "running": "arrow.triangle.2.circlepath",
                "done": "checkmark.circle.fill", "paused": "pause.circle", "cancelled": "xmark.circle"][state] ?? "scope"
    }
    static let hybridLibrary = "library_hybrid"
    static let hybridNotice = "电脑上的离线模型会处理步骤问题和指定目录内的公开资料。每步消耗一次资料库检索额度。索引未完成或模型不可用时会改用关键词。"
    static let methods = ["checklist":"手动清单", "outline":"生成研究提纲", "library":"本地资料库",
                          hybridLibrary:"本地资料库 · 混合检索",
                          "web":"联网研究", "codex":"Codex 只读研究"]
    var methodName: String { Self.methods[method] ?? method }
    var reasonText: String? {
        guard let reason, !reason.isEmpty else { return nil }
        return ["interrupted":"上次执行已中断。请核对用量后决定是否继续。",
                "policy_changed":"后台设置已变更，定时授权已撤回。",
                "step_limit":"执行次数已达上限，请检查目标。",
                "timeout":"处理超时，已停止。", "expired":"目标已过期，请修改计划。",
                "invalid_result":"结果不符合保存要求，已拦截。",
                "tool_denied":"工具授权已失效或问题包含敏感信息。", "tool_error":"工具未能完成，已停止。请核对用量和电脑配置。",
                "web_daily":"今日联网检索次数已用完。", "codex_daily":"今日 Codex 回合已用完。",
                "host_web_daily":"电脑今天的共享检索次数已用完。", "host_codex_daily":"电脑今天的共享 Codex 回合已用完。",
                "no_evidence":"未找到可引用的证据。请改写问题后再试。",
                "per_run":"已达本轮上限。", "execution_error":"执行失败，请检查电脑上的服务。"][reason]
            ?? AnalysisRun(id: id, category: "research", model: "", status: "blocked", reason: reason, output: nil, scheduled: nil).label
    }
}

struct GoalInput: Codable, Sendable {
    var request_id = UUID().uuidString
    var title = ""
    var criterion = ""
    var method = "outline"
    var questions = [String]()
    var priority = 1
    var days = 7
    var valid: Bool {
        let keys = questions.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased() }
        return !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            title.unicodeScalars.count <= 240 && criterion.unicodeScalars.count <= 300 &&
            questions.count <= 5 && questions.allSatisfy { $0.unicodeScalars.count <= 240 } &&
            !keys.contains("") && Set(keys).count == keys.count &&
            StewardGoal.methods[method] != nil && (0...2).contains(priority) && (1...30).contains(days)
    }
    init(goal: StewardGoal? = nil) {
        guard let goal else { return }
        title = goal.title
        criterion = goal.criterion ?? ""
        method = goal.method
        priority = goal.priority
        questions = goal.steps.map(\.question)
        days = min(30, max(1, Int(ceil(goal.expires.timeIntervalSinceNow / 86400))))
    }
}

struct GoalCommand: Encodable, Sendable {
    let version: Int
    let action: String
    var policy_version: Int?
    var step: Int?
    var plan: GoalInput?
}

struct GoalService: Sendable {
    let api: any CompanionTransport

    func list() async throws -> [StewardGoal] { try await api.get("v2/goals", as: [StewardGoal].self) }
    func detail(_ id: String) async throws -> StewardGoal { try await api.get("v2/goals/" + id, as: StewardGoal.self) }
    func policy() async throws -> AnalysisPolicy { try await api.get("v2/background/policy", as: AnalysisPolicy.self) }

    func save(_ plan: GoalInput, editing: StewardGoal?) async throws -> StewardGoal {
        guard plan.valid else { throw ClientError.message("请检查目标和各步骤的内容。") }
        if let editing {
            let command = GoalCommand(version: editing.version, action: "replan", plan: plan)
            return try await api.post("v2/goals/" + editing.id + "/commands", body: command, as: StewardGoal.self)
        }
        return try await api.post("v2/goals", body: plan, as: StewardGoal.self)
    }

    func perform(_ action: String, goal: StewardGoal, policy: AnalysisPolicy?) async throws -> StewardGoal {
        let permitted = ["arm", "run"].contains(action)
        let command = GoalCommand(version: goal.version, action: action,
            policy_version: permitted ? policy?.version : nil, step: action == "check" ? goal.completed + 1 : nil)
        return try await api.post("v2/goals/" + goal.id + "/commands", body: command, as: StewardGoal.self)
    }

    func delete(_ goal: StewardGoal) async throws {
        let command = GoalCommand(version: goal.version, action: "delete")
        _ = try await api.post("v2/goals/" + goal.id + "/commands", body: command, as: Acceptance.self)
    }
}

extension AnalysisPolicy {
    var researchModel: String { routes["research"]?.model ?? "" }

    func researchProblem(for goal: StewardGoal) -> String? { researchProblem(forMethod: goal.method) }
    func researchProblem(forMethod method: String) -> String? {
        if !enabled || paused { return "请先在「设置」开启或恢复后台分析。" }
        guard let route = routes["research"], route.limit > 0 else { return "请先为研究任务分配次数。" }
        if method == "web" {
            return web_provider != nil && (web_daily ?? 0) > 0 ? nil : "请在电脑配置联网服务，再在「设置」分配联网次数。"
        }
        if method == "codex" {
            return codex_model != nil && (codex_daily ?? 0) > 0 ? nil : "请在电脑配置独立的 Codex 档案，再在「设置」分配回合。"
        }
        guard (model_limits[route.model] ?? 0) > 0 else {
            return "请在「设置」为研究提纲和对应模型分配次数。"
        }
        let local = route.model == "builtin/extractive" || route.model.hasPrefix("ollama/")
        if ["library", StewardGoal.hybridLibrary].contains(method) && ((library_daily ?? 0) == 0 || !local) {
            return "请为本地资料库分配检索次数，并选择本地模型。"
        }
        return nil
    }

    func notice(for goal: StewardGoal, automatic: Bool) -> String {
        var message = automatic ? "从下个可用整理窗口起自动推进，直到完成、撤回或到期。" : "现在按顺序执行，最多 \(min(per_run, goal.steps.count - goal.completed)) 个步骤。"
        if ["web", "codex"].contains(goal.method) {
            let channel = goal.method == "web" ? web_provider ?? "" : "Codex \(codex_model ?? "")"
            message += "\n以下问题将逐条发送到 \(channel)，每步扣一次研究额度。"
            if goal.method == "codex" { message += "\n每步占用一个 Codex 回合，可能消耗套餐或产生费用。未授权访问项目。" }
            else { message += "\n搜索服务可能转发查询。确认内容可以公开。" }
            let steps = goal.steps.dropFirst(goal.completed)
            for step in steps { message += "\n\(step.number). \(step.question)" }
            return message
        }
        message += "\n分析模型为 \(researchModel == "builtin/extractive" ? "本地文本摘录" : researchModel)，消耗研究额度。"
        if Self.isCloud(researchModel) { message += "\n目标、完成条件和步骤内容将发送给所选的云端模型，可能产生 API 费用。" }
        if goal.method == "library" { message += "\n每个步骤可以检索一次电脑指定的本地资料。" }
        if goal.method == StewardGoal.hybridLibrary { message += "\n" + StewardGoal.hybridNotice }
        return message
    }
}
