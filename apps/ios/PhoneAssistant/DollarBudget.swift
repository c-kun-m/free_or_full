import SwiftUI

struct DollarSheet: Decodable, Sendable {
    struct Price: Decodable, Identifiable, Sendable {
        let model: String
        let input_cents_per_million, output_cents_per_million, reserve_micro: Int
        var id: String { model }
        var minimum: Int { reserve_micro / 10_000 + (reserve_micro % 10_000 == 0 ? 0 : 1) }
    }
    let id: String
    let active: Bool
    let valid_until: String
    let prices: [Price]
}

extension AnalysisPolicy {
    func dollarProblem(host: HostBudget?, usd: DollarSheet?) -> String? {
        let models = Set(routes.values.map(\.model).filter(Self.isUSD))
        guard let usd_price_id else {
            return models.isEmpty && daily_cents == nil && monthly_cents == nil ? nil : "请先启用美元后台额度。"
        }
        guard let usd, let host, usd.id == usd_price_id, usd.active else {
            return "美元计价表不可用，请关闭美元计费或刷新。"
        }
        guard !models.isEmpty else { return "请给至少一类任务选择美元模型，或关闭美元计费。" }
        let tiers = usd.prices.filter { models.contains($0.model) }
        guard Set(tiers.map(\.model)) == models, tiers.allSatisfy({ $0.minimum > 0 }),
              let minimum = tiers.map(\.minimum).max() else { return "所选模型没有可用的美元报价。" }
        guard let daily_cents, let monthly_cents, daily_cents >= minimum, monthly_cents >= minimum,
              daily_cents <= host.daily_cents ?? 0, monthly_cents <= host.monthly_cents ?? 0 else {
            return "美元日、月上限各需至少 \(minimum) 美分，且不能超过电脑上限。"
        }
        return nil
    }
}

struct DollarBudgetEditor: View {
    @Binding var draft: AnalysisPolicy
    let host: HostBudget
    let sheet: DollarSheet

    var body: some View {
        Section {
            Toggle("允许美元后台计费", isOn: Binding(get: { draft.usd_price_id != nil }, set: { enabled in
                if enabled { draft.usd_price_id = sheet.id }
                else { draft.disableUSD() }
            }))
            .disabled(!sheet.active && draft.usd_price_id == nil)
            if draft.usd_price_id != nil {
                amount("每日上限（美分）", $draft.daily_cents)
                amount("每月上限（美分）", $draft.monthly_cents)
            }
            if !sheet.active { Text("报价已过期，美元调用已停止。").foregroundStyle(.red) }
            DisclosureGroup("查看模型报价和预留") {
                ForEach(sheet.prices) { item in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(item.model).font(.subheadline).bold()
                        Text("每百万 token 输入 \(item.input_cents_per_million) 美分，输出 \(item.output_cents_per_million) 美分。每次需可用 \(item.minimum) 美分。")
                            .foregroundStyle(.secondary).font(.caption)
                    }
                }
            }
        } header: { Text("云端后台 · 美元") } footer: {
            Text("电脑共享上限为每天 \(host.daily_cents ?? 0) 美分、每月 \(host.monthly_cents ?? 0) 美分。100 美分为 1 美元。开启后在下方选择模型。关闭会将对应类别次数清零。与人民币分别计量。报价有效期至 \(String(sheet.valid_until.prefix(10))) 零点。")
        }
    }

    private func amount(_ title: String, _ value: Binding<Int?>) -> some View {
        HStack {
            Text(title)
            Spacer()
            TextField("0", text: Binding(get: { value.wrappedValue.map(String.init) ?? "" },
                                          set: { value.wrappedValue = Int($0) }))
                .keyboardType(.numberPad).multilineTextAlignment(.trailing).monospacedDigit().frame(width: 104)
        }
    }
}

struct DollarUsage: View {
    let usage: AnalysisUsage
    private func usd(_ amount: Int?) -> String { String(format: "$%.6f", Double(amount ?? 0) / 1_000_000) }
    var body: some View {
        LabeledContent("今日美元占用", value: usd(usage.usd_today_micro))
        LabeledContent("本月美元占用", value: usd(usage.usd_month_micro))
        if (usage.usd_held_micro ?? 0) > 0 { LabeledContent("本月美元预留", value: usd(usage.usd_held_micro)) }
        if (usage.usd_unknown_micro ?? 0) > 0 {
            LabeledContent("本月美元待核对", value: usd(usage.usd_unknown_micro)).foregroundStyle(.orange)
        }
        Text("含预留和待核对金额。本月已报告 \(usage.usd_month_input ?? 0) 个输入 token、\(usage.usd_month_output ?? 0) 个输出 token。费用以服务商账单为准。")
            .font(.caption).foregroundStyle(.secondary)
    }
}
