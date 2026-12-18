import Foundation
import Combine

struct AnalysisPolicy: Codable, Equatable, Sendable {
    struct Route: Codable, Equatable, Sendable {
        var limit: Int
        var model: String
    }
    static let categories = ["memory", "reflection", "research"]
    static let names = ["memory": "记忆整理", "reflection": "复盘反思", "research": "研究提纲"]
    var version: Int
    var enabled: Bool
    var paused: Bool
    var daily: Int
    var weekly: Int
    var per_run: Int
    var daily_seconds: Int
    var run_seconds: Int
    var routes: [String: Route]
    var model_limits: [String: Int]
    var dream_enabled: Bool? = nil
    var dream_at: String? = nil
    var collect_chats: Bool? = nil
    var suggest_goals: Bool? = nil
    var usd_price_id: String? = nil
    var daily_cents: Int? = nil
    var monthly_cents: Int? = nil
    var price_id: String? = nil
    var daily_fen: Int? = nil
    var monthly_fen: Int? = nil
    var cloud_chats: Bool? = nil
    var library_daily: Int? = nil
    var web_provider: String? = nil
    var web_daily: Int? = nil
    var codex_model: String? = nil
    var codex_daily: Int? = nil

    var problem: String? {
        guard (0...10000).contains(daily), (0...70000).contains(weekly),
              (0...100).contains(per_run), (0...86400).contains(daily_seconds),
              run_seconds >= 0, run_seconds <= daily_seconds else { return "请检查请求上限和时长，单次时长不能超过每日时长。" }
        if enabled && min(daily, weekly, per_run, run_seconds) == 0 { return "开启分析时，请为请求和时长设置正数上限。" }
        guard Set(routes.keys) == Set(Self.categories),
              routes.values.allSatisfy({ (0...daily).contains($0.limit) && model_limits[$0.model] != nil }),
              model_limits.values.allSatisfy({ (0...10000).contains($0) }) else { return "请检查各类任务的模型和每日上限。" }
        if routes.values.reduce(0, { $0 + $1.limit }) > daily { return "三类任务分配的次数之和超过了每日上限。" }
        return nil
    }

    func applying(_ preset: Self) -> Self {
        var copy = preset
        copy.version = version
        copy.paused = paused && copy.enabled
        if dream_at != nil {
            copy.dream_at = dream_at
            copy.dream_enabled = copy.enabled && dream_enabled == true
            copy.collect_chats = copy.dream_enabled == true && collect_chats == true
            if suggest_goals != nil { copy.suggest_goals = copy.dream_enabled == true && suggest_goals == true }
        }
        for (key, route) in routes where copy.model_limits[route.model] != nil {
            copy.routes[key]?.model = route.model
        }
        if copy.enabled {
            copy.usd_price_id = usd_price_id
            copy.daily_cents = daily_cents
            copy.monthly_cents = monthly_cents
            copy.price_id = price_id
            copy.daily_fen = daily_fen
            copy.monthly_fen = monthly_fen
            copy.cloud_chats = cloud_chats
            copy.library_daily = library_daily
            copy.web_provider = web_provider
            copy.web_daily = web_daily
            copy.codex_model = codex_model
            copy.codex_daily = codex_daily
        } else {
            copy.disableCloud()
        }
        return copy
    }
}

struct AnalysisUsage: Decodable, Sendable {
    let today, week, held_today, unknown_today, used_or_reserved_ms: Int
    let day_resets, week_resets: String
    let today_micro, month_micro, held_micro, unknown_micro: Int?
    let month_input, month_output, library_today: Int?
    let web_today, codex_today: Int?
    let usd_today_micro, usd_month_micro, usd_held_micro, usd_unknown_micro: Int?
    let usd_month_input, usd_month_output: Int?
}

struct AnalysisRun: Decodable, Sendable {
    let id, category, model, status: String
    let reason, output: String?
    let scheduled: Bool?
    var active: Bool { ["running", "cancel_requested"].contains(status) }
    var label: String {
        if let reason {
            return ["cost_daily": "本设备今日可用金额不足", "cost_monthly": "本设备本月可用金额不足",
                    "host_daily": "电脑共享日额度不足", "host_monthly": "电脑共享月额度不足",
                    "usd_cost_daily": "本设备今日美元额度不足", "usd_cost_monthly": "本设备本月美元额度不足",
                    "usd_host_daily": "电脑共享美元日额度不足", "usd_host_monthly": "电脑共享美元月额度不足",
                    "price_expired": "电脑计价表已失效，未调用云端", "cost_unknown": "用量未确认，已保留预留金额，未自动重试",
                    "private_input": "含疑似凭证，已阻止发送", "input_size": "内容过长，未提交计费请求",
                    "library_daily": "资料库今日检索次数已用完", "library_error": "资料库不可用，未继续分析",
                    "daily": "今日额度已用完", "weekly": "本周额度已用完", "category": "此类任务今日额度已用完",
                    "model": "此模型今日额度已用完", "per_run": "达到单次上限", "time": "已达到时长上限",
                    "invalid_draft": "草稿不符合保存要求，请检查来源。", "disabled": "后台分析已关闭或暂停", "execution_error": "分析失败，请检查电脑上的模型和授权。"][reason] ?? reason
        }
        return ["running": "分析中", "cancel_requested": "正在停止", "cancelled": "已停止", "interrupted": "电脑服务已中断",
                "succeeded": "已完成", "failed": "分析失败"][status] ?? status
    }
}

private struct ModelCatalog: Decodable, Sendable {
    let demo: Bool
    let models: [String]
    let host: HostBudget?
    let price: FlashPrice?
    let usd: DollarSheet?
}
private struct LatestAnalysis: Decodable, Sendable { let run: AnalysisRun? }
private struct PolicyRevision: Encodable, Sendable { let version: Int }
private struct AnalysisRequest: Encodable, Sendable {
    let request_id, category: String
    let scenario, note: String?
    let version: Int?
}

@MainActor
final class AnalysisSettings: ObservableObject {
    @Published private(set) var saved: AnalysisPolicy?
    @Published private(set) var usage: AnalysisUsage?
    @Published private(set) var latest: AnalysisRun?
    @Published private(set) var available: Bool?
    @Published private(set) var host: HostBudget?
    @Published private(set) var price: FlashPrice?
    @Published private(set) var usd: DollarSheet?
    var validation: String? { draft?.budgetProblem(host: host, price: price, usd: usd) }
    @Published private(set) var busy = false
    @Published var issue: String?
    @Published var draft: AnalysisPolicy?
    @Published var note = ""
    @Published var category = "memory"
    private var presets: [String: AnalysisPolicy] = [:]
    private let api: any CompanionTransport
    private let demo: Bool
    private var pending: AnalysisRequest?
    private let base = "v2/background/"
    init(api: any CompanionTransport, demo: Bool) {
        self.api = api
        self.demo = demo
    }
    var dirty: Bool { draft != saved }
    var canRun: Bool {
        guard let saved, saved.enabled, !saved.paused, !dirty, !busy, latest?.active != true else { return false }
        return demo || (!note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && note.utf8.count <= 16000)
    }

    func select(_ name: String) {
        guard let preset = presets[name], let draft else { return }
        self.draft = draft.applying(preset)
    }

    private func perform(_ action: @MainActor () async throws -> Void) async {
        guard !busy else { return }
        busy = true
        issue = nil
        defer { busy = false }
        do { try await action() }
        catch ClientError.http(409, _) { issue = "电脑上的设置已变化，请重新载入后再修改。" }
        catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }

    private func activity() async throws {
        latest = try await api.get("v2/runs/latest", as: LatestAnalysis.self).run
        usage = try await api.get("v2/usage", as: AnalysisUsage.self)
    }

    func load() async {
        await perform {
            let catalog = try await api.get("v2/models", as: ModelCatalog.self)
            guard catalog.demo == demo else { throw ClientError.message("连接已变化，请重新连接电脑。") }
            host = catalog.host
            price = catalog.price
            usd = catalog.usd
            available = !catalog.models.isEmpty
            guard available == true else { return }
            presets = try await api.get(base + "presets", as: [String: AnalysisPolicy].self)
            let current = try await api.get(base + "policy", as: AnalysisPolicy.self)
            saved = current
            draft = current
            try await activity()
        }
    }

    func save() async {
        guard var draft, dirty, validation == nil else { return }
        if !draft.sendsChats { draft.cloud_chats = nil }
        await perform {
            let next = try await api.put(base + "policy", body: draft, as: AnalysisPolicy.self)
            saved = next
            self.draft = next
            try await activity()
        }
    }

    func pauseOrResume() async {
        guard let saved else { return }
        await perform {
            let next = try await api.post(base + (saved.paused ? "resume" : "pause"),
                body: PolicyRevision(version: saved.version), as: AnalysisPolicy.self)
            self.saved = next
            draft?.version = next.version
            draft?.paused = next.paused
            try await activity()
        }
    }

    func start() async {
        guard let saved, canRun else { return }
        // Keep the same identifier when a response was lost and the user retries.
        let request: AnalysisRequest
        if let pending, pending.category == category, pending.note == (demo ? nil : note),
           pending.version == (demo ? nil : saved.version) {
            request = pending
        } else {
            request = AnalysisRequest(request_id: UUID().uuidString, category: category, scenario: demo ? "single" : nil,
                note: demo ? nil : note, version: demo ? nil : saved.version)
        }
        pending = request
        await perform {
            latest = try await api.post(demo ? "v2/demo/runs" : "v2/runs", body: request, as: AnalysisRun.self)
            pending = nil
            note = ""
            try await activity()
        }
    }

    func stop() async {
        guard let latest, latest.active else { return }
        await perform {
            self.latest = try await api.post("v2/runs/" + latest.id + "/commands", body: ["action": "cancel"], as: AnalysisRun.self)
            try await activity()
        }
    }

    func monitor() async {
        while latest?.active == true && !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            if !busy {
                await perform { try await activity() }
                if issue != nil { return }
            }
        }
    }
}
