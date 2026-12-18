import SwiftUI

struct HostBudget: Decodable, Sendable {
    let daily_fen, monthly_fen: Int
    let library: Bool
    var web_provider: String? = nil
    var web_daily: Int? = nil
    var codex_model: String? = nil
    var codex_daily: Int? = nil
}

struct FlashPrice: Decodable, Sendable {
    let id, model, currency, valid_until: String
    let active: Bool
    let reserve_micro, input_per_million, output_per_million: Int
    var minimumFen: Int { reserve_micro / 10_000 + (reserve_micro % 10_000 == 0 ? 0 : 1) }
}

extension AnalysisPolicy {
    static let flash = "deepseek/deepseek-flash"
    var visibleModels: [String] {
        model_limits.keys.filter { $0 != Self.flash || price_id != nil }.sorted()
    }
    var sendsChats: Bool { collect_chats == true && routes["memory"]?.model == Self.flash }
    var cloudCategories: [String] {
        Self.categories.filter { routes[$0]?.model == Self.flash }.map { Self.names[$0] ?? $0 }
    }
    mutating func disableCloud() {
        price_id = nil
        daily_fen = nil
        monthly_fen = nil
        cloud_chats = nil
        // The user must deliberately re-enable a category after removing its model.
        for key in Self.categories where routes[key]?.model == Self.flash {
            if let local = visibleModels.first { routes[key] = Route(limit: 0, model: local) }
        }
    }

    mutating func disableExternalTools() {
        web_provider = nil
        web_daily = nil
        codex_model = nil
        codex_daily = nil
    }

    func budgetProblem(host: HostBudget?, price: FlashPrice?) -> String? {
        if let problem { return problem }
        if !(0...(host?.web_daily ?? 0)).contains(web_daily ?? 0) ||
           ((web_daily ?? 0) > 0 && (web_provider == nil || web_provider != host?.web_provider)) ||
           ((web_daily ?? 0) == 0 && web_provider != nil) { return "请检查联网服务和每日次数，不能超过电脑上限。" }
        if !(0...(host?.codex_daily ?? 0)).contains(codex_daily ?? 0) ||
           ((codex_daily ?? 0) > 0 && (codex_model == nil || codex_model != host?.codex_model)) ||
           ((codex_daily ?? 0) == 0 && codex_model != nil) { return "请检查 Codex 模型和每日次数，不能超过电脑上限。" }
        if let limit = library_daily, !(0...1000).contains(limit) { return "资料库每日次数应在 0 到 1,000 之间。" }
        if (library_daily ?? 0) > 0 && (host?.library != true || routes["research"]?.model == Self.flash) {
            return "本地资料只可交给本地模型。请关闭资料检索或更换研究模型。"
        }
        guard let price_id else { return cloudCategories.isEmpty ? nil : "请先启用云端后台额度。" }
        guard let host, let price, price.id == price_id, price.model == Self.flash, price.currency == "CNY", price.active else {
            return "价格版本不可用，请关闭云端后台或刷新电脑配置。"
        }
        guard let day = daily_fen, let month = monthly_fen, day >= price.minimumFen, month >= price.minimumFen,
              day <= host.daily_fen, month <= host.monthly_fen else {
            return "日、月上限各需至少 \(price.minimumFen) 分，且不能超过电脑上限。"
        }
        if sendsChats && cloud_chats != true { return "请明确允许发送收集的提问，或关闭自动收集。" }
        return nil
    }

    var confirmation: String {
        var text = "新设置立即生效，正在运行的分析会停止。已用次数会保留。"
        if enabled && !cloudCategories.isEmpty {
            text += "\n\(cloudCategories.joined(separator: "、"))将把已排队和后续资料发送给 DeepSeek，可能单独计费。每天最多 \(daily_fen ?? 0) 分，每月最多 \(monthly_fen ?? 0) 分。"
        }
        if sendsChats { text += "\n其中包含自动收集的对话提问。" }
        if (library_daily ?? 0) > 0 { text += "\n研究任务可以查阅电脑指定的本地资料库。" }
        if let web_provider { text += "\n联网服务 \(web_provider)，每天最多 \(web_daily ?? 0) 次。" }
        if let codex_model { text += "\nCodex \(codex_model) 每天最多 \(codex_daily ?? 0) 个回合，可能产生账号用量。" }
        text += "\n已授权定时推进的目标需要重新确认。"
        return text
    }
}

struct BackgroundBudget: View {
    @Binding var draft: AnalysisPolicy
    let host: HostBudget?
    let price: FlashPrice?

    var body: some View {
        if let price, let host {
            Section {
                Toggle("允许 DeepSeek 后台计费", isOn: Binding(get: { draft.price_id != nil }, set: { enabled in
                    if enabled { draft.price_id = price.id }
                    else { draft.disableCloud() }
                }))
                .disabled(!price.active && draft.price_id == nil)
                if draft.price_id != nil {
                    amount("每日上限（分）", $draft.daily_fen)
                    amount("每月上限（分）", $draft.monthly_fen)
                    if draft.sendsChats {
                        Toggle("允许向 DeepSeek 发送自动收集的提问", isOn: Binding(
                            get: { draft.cloud_chats == true }, set: { draft.cloud_chats = $0 }))
                    }
                }
                if !price.active { Text("价格已失效，付费调用已停止。").foregroundStyle(.red) }
            } header: { Text("云端后台 · 人民币") } footer: {
                Text("电脑共享上限为每天 \(host.daily_fen) 分、每月 \(host.monthly_fen) 分。每次需可用 \(price.minimumFen) 分，核对用量后释放余量。每百万 token 按输入 \(price.input_per_million) 元、输出 \(price.output_per_million) 元保守估算。价格有效期至 \(String(price.valid_until.prefix(10))) 零点。开启后还需在下方选择模型。关闭会将原云端类别次数置零。")
            }
            .onChange(of: draft.sendsChats) { _, needed in
                if !needed { draft.cloud_chats = nil }
            }
        }
        if let provider = host?.web_provider, let cap = host?.web_daily, cap > 0 {
            Section {
                LabeledContent("检索服务", value: provider)
                Stepper("每日最多 \(draft.web_daily ?? 0) 次", value: Binding(get: { draft.web_daily ?? 0 }, set: { count in
                    draft.web_daily = count > 0 ? count : nil
                    draft.web_provider = count > 0 ? provider : nil
                }), in: 0...cap)
            } header: { Text("联网研究") } footer: {
                Text("电脑共用 \(cap) 次。0 次表示关闭。每个目标要另行确认，只发送各步骤的问题。搜索服务可能将查询交给其他搜索引擎。")
            }
        }
        if let model = host?.codex_model, let cap = host?.codex_daily, cap > 0 {
            Section {
                LabeledContent("Codex 模型", value: model)
                Stepper("每日最多 \(draft.codex_daily ?? 0) 个回合", value: Binding(get: { draft.codex_daily ?? 0 }, set: { count in
                    draft.codex_daily = count > 0 ? count : nil
                    draft.codex_model = count > 0 ? model : nil
                }), in: 0...cap)
            } header: { Text("电脑 Codex · 只读问答") } footer: {
                Text("电脑共用 \(cap) 个回合。0 表示关闭。单独授权后才发送当前步骤。每步占用一个回合和一次研究额度，可能消耗套餐用量或产生费用。金额以账号账单为准。")
            }
        }
        if host?.library == true {
            Section {
                amount("每日检索次数", $draft.library_daily)
            } header: { Text("本地资料库") } footer: {
                Text("设为 0 即关闭。每份研究任务可只读检索一次电脑指定的公开资料，检索结果仅交给本地模型。")
            }
        }
    }

    private func amount(_ label: String, _ value: Binding<Int?>) -> some View {
        HStack {
            Text(label)
            Spacer()
            TextField("0", text: Binding(
                get: { value.wrappedValue.map { String($0) } ?? "" },
                set: { text in value.wrappedValue = Int(text) }))
                .keyboardType(.numberPad).multilineTextAlignment(.trailing).monospacedDigit()
                .frame(width: 104)
        }
    }
}

struct BudgetUsage: View {
    let usage: AnalysisUsage
    let policy: AnalysisPolicy

    private func cny(_ micro: Int?) -> String {
        String(format: "¥%.6f", Double(micro ?? 0) / 1_000_000)
    }
    var body: some View {
        if policy.price_id != nil || (usage.month_micro ?? 0) > 0 {
            LabeledContent("今日后台占用", value: cny(usage.today_micro))
            LabeledContent("本月后台占用", value: cny(usage.month_micro))
            if (usage.held_micro ?? 0) > 0 { LabeledContent("本月预留", value: cny(usage.held_micro)) }
            if (usage.unknown_micro ?? 0) > 0 {
                LabeledContent("本月待核对", value: cny(usage.unknown_micro)).foregroundStyle(.orange)
            }
            Text("含预留和待核对金额。已回报的本月输入 \(usage.month_input ?? 0) token、输出 \(usage.month_output ?? 0) token。实际费用以服务商账单为准。")
                .font(.caption).foregroundStyle(.secondary)
        }
        if (policy.web_daily ?? 0) > 0 || (usage.web_today ?? 0) > 0 {
            LabeledContent("今日联网", value: "\(usage.web_today ?? 0) / \(policy.web_daily ?? 0) 次")
        }
        if (policy.codex_daily ?? 0) > 0 || (usage.codex_today ?? 0) > 0 {
            LabeledContent("今日 Codex", value: "\(usage.codex_today ?? 0) / \(policy.codex_daily ?? 0) 回合")
        }
        if (policy.library_daily ?? 0) > 0 || (usage.library_today ?? 0) > 0 {
            LabeledContent("今日资料检索", value: "\(usage.library_today ?? 0) / \(policy.library_daily ?? 0) 次")
        }
    }
}
