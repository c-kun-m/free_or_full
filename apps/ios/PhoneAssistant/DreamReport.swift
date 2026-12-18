import SwiftUI

struct DreamReport: Decodable, Sendable {
    struct Day: Decodable, Identifiable, Sendable {
        let date: String
        let total, memory, reflection, research, web, codex, library, unknown, reserved: Int
        let amount_micro, elapsed_ms: Int64
        let usd_micro: Int64?
        var id: String { date }
        var cost: String { String(format: "¥%.6f", Double(amount_micro) / 1_000_000) }
    }

    struct Run: Decodable, Identifiable, Sendable {
        let id, category, model, status: String
        let reason, memory_id, memory_state: String?
        let manual: Bool
        let started_ms, ended_ms: Int64
        let source_count, suggestions, changes: Int
        var title: String { AnalysisPolicy.names[category] ?? category }
        var active: Bool { status == "running" }
        var label: String {
            AnalysisRun(id: id, category: category, model: model, status: status,
                reason: reason, output: nil, scheduled: true).label
        }
        var started: Date? { started_ms > 0 ? Date(timeIntervalSince1970: Double(started_ms) / 1000) : nil }
    }
    let days: [Day]
    let runs: [Run]
    let queue: [String: Int]
    let held, proposed, pending, changes: Int
    let generated_ms: Int64
    var total: Int { days.reduce(0) { $0 + $1.total } }
    var reviewCount: Int { pending + changes + proposed }
    var summary: String {
        let parts = [pending > 0 ? "\(pending) 条记忆草稿" : nil,
                     proposed > 0 ? "\(proposed) 个建议目标" : nil,
                     changes > 0 ? "\(changes) 条成长建议或观点" : nil].compactMap { $0 }
        if parts.isEmpty { return "没有待确认的整理成果。" }
        return "有" + parts.joined(separator: "、") + "待确认。"
    }
}

struct AdvanceDream: Encodable, Sendable, Identifiable {
    var request_id = UUID().uuidString
    let category: String
    let version: Int
    var id: String { request_id }
}

struct DreamReportView: View {
    let api: any CompanionTransport
    @EnvironmentObject private var model: AssistantModel
    @ObservedObject var voice: VoiceController
    @State private var report: DreamReport?
    @State private var policy: AnalysisPolicy?
    @State private var issue: String?
    @State private var busy = false
    @State private var memory: MemoryEntry?
    @State private var request: AdvanceDream?
    @State private var submitted: AdvanceDream?
    @State private var cancelling: DreamReport.Run?

    var body: some View {
        List {
            if let issue {
                Section {
                    Text(issue).foregroundStyle(.red)
                    if let old = submitted {
                        Button("使用相同编号重试") { Task { await advance(old) } }
                    }
                    Button("刷新报告") { Task { await load() } }
                }
            }
            if let report, let policy {
                Section {
                    Text(report.summary).font(.headline)
                    if report.held > 0 {
                        Label("\(report.held) 份资料已搁置，请在记忆页决定是否重新排队。", systemImage: "exclamationmark.circle")
                            .font(.subheadline).foregroundStyle(.orange)
                    }
                    if policy.enabled && !policy.paused && policy.dream_enabled == true {
                        LabeledContent("每日整理时间", value: "\(policy.dream_at ?? "02:00") 北京时间")
                    } else {
                        Label("定时整理未开启或已暂停", systemImage: "pause.circle").foregroundStyle(.secondary)
                    }
                    Button("朗读概况", systemImage: "speaker.wave.2") {
                        voice.speak(report.summary + "近七天共使用 \(report.total) 次后台额度。")
                    }
                }
                Section {
                    ForEach(AnalysisPolicy.categories, id: \.self) { key in
                        let n = report.queue[key] ?? 0
                        let route = policy.routes[key]
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(AnalysisPolicy.names[key] ?? key)
                                Spacer()
                                Text("\(n) 份待处理").foregroundStyle(.secondary)
                            }
                            Text("\(route?.model ?? "") · 每日 \(route?.limit ?? 0) 次").font(.caption).foregroundStyle(.secondary)
                            if n > 0 {
                                Button("现在整理一批") {
                                    request = AdvanceDream(category: key, version: policy.version)
                                }.buttonStyle(.borderless)
                                .disabled(!policy.enabled || policy.paused || policy.dream_enabled != true ||
                                    (route?.limit ?? 0) == 0 || submitted != nil || report.runs.contains(where: \.active))
                            }
                        }
                    }
                } header: { Text("整理队列") } footer: {
                    Text("手动整理消耗相同的模型、时长和金额额度。一次最多处理 12 条，多余资料继续留在队列。研究目标中的联网和 Codex 需单独授权。")
                }
                SevenDayUsage(report: report)
                Section("最近的整理任务") {
                    if report.runs.isEmpty { Text("还没有整理记录。").foregroundStyle(.secondary) }
                    ForEach(report.runs) { run in
                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                Text(run.title).font(.headline)
                                Spacer()
                                Text(run.label).font(.subheadline).foregroundStyle(.secondary)
                            }
                            if let start = run.started {
                                Text("\(run.manual ? "手动" : "定时") · \(start.formatted(date: .abbreviated, time: .shortened))")
                            }
                            Text("\(run.model) · \(run.source_count) 份资料").font(.caption).foregroundStyle(.secondary)
                            if run.suggestions + run.changes > 0 {
                                Text("\(run.suggestions) 个目标建议 · \(run.changes) 条成长建议或观点").font(.footnote)
                            }
                            if let id = run.memory_id {
                                Button(run.memory_state == "confirmed" ? "查看记忆和来源" : "核对草稿和来源") { Task { await open(id) } }
                                    .buttonStyle(.borderless)
                            } else if run.active {
                                Button("停止这一轮", role: .destructive) { cancelling = run }.buttonStyle(.borderless)
                            }
                        }.padding(.vertical, 3)
                    }
                }
            } else if busy { ProgressView("读取电脑上的整理报告") }
        }
        .navigationTitle("整理报告").disabled(busy)
        .refreshable { await load() }
        .task { await load() }
        .task(id: report?.runs.first(where: \.active)?.id) {
            guard report?.runs.contains(where: \.active) == true else { return }
            while !Task.isCancelled && report?.runs.contains(where: \.active) == true {
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                await load()
                if issue != nil { break }
            }
        }
        .sheet(item: $memory, onDismiss: { model.refreshOfflineMemory(); Task { await load() } }) { item in
            MemoryEditor(api: api, entry: item) {
                if model.offlineMemory != nil { model.keepMemory([], generation: model.connectionGeneration) }
            }
        }
        .alert("立即整理一批资料？", isPresented: Binding(get: { request != nil }, set: { if !$0 { request = nil } }), presenting: request) { cmd in
            Button("开始整理") { Task { await advance(cmd) } }
            Button("取消", role: .cancel) {}
        } message: { cmd in
            let target = policy?.routes[cmd.category]?.model ?? ""
            Text("使用 \(target)，消耗后台额度。" + (AnalysisPolicy.isCloud(target) ? "这一批资料会发给所选的云端模型，可能产生 API 费用。" : "处理结果先存为草稿。"))
        }
        .alert("停止本次整理？", isPresented: Binding(get: { cancelling != nil }, set: { if !$0 { cancelling = nil } }), presenting: cancelling) { run in
            Button("停止", role: .destructive) { Task { await stop(run) } }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("已经发出的请求可能计费，未完成的资料会保留供你核对。") }
    }

    private func load() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let saved = try await GoalService(api: api).policy()
            let summary = try await api.get("v2/dreams/report", as: DreamReport.self)
            guard !Task.isCancelled else { return }
            policy = saved
            report = summary
            if submitted != nil { issue = "上次提交还没有收到回执。请使用相同编号重试。" }
            else { issue = nil }
        } catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }

    private func advance(_ cmd: AdvanceDream) async {
        guard !busy else { return }
        submitted = cmd
        busy = true
        do {
            _ = try await api.post("v2/dreams/advance", body: cmd, as: AnalysisRun.self)
            submitted = nil
            busy = false
            await load()
        } catch {
            if case ClientError.http(let status, _) = error, (400...499).contains(status) { submitted = nil }
            busy = false
            issue = error.localizedDescription
        }
    }

    private func stop(_ run: DreamReport.Run) async {
        do {
            _ = try await api.post("v2/runs/" + run.id + "/commands", body: ["action":"cancel"], as: AnalysisRun.self)
            await load()
        } catch { issue = error.localizedDescription }
    }

    private func open(_ id: String) async {
        do { memory = try await api.get("v2/memories/" + id, as: MemoryEntry.self) }
        catch { issue = error.localizedDescription }
    }
}

private struct SevenDayUsage: View {
    let report: DreamReport
    @State private var selected: String?
    private var peak: Int { max(report.days.map(\.total).max() ?? 0, 1) }

    var body: some View {
        Section {
            HStack(alignment: .bottom) {
                ForEach(report.days.reversed()) { day in
                    let chosen = day.date == (selected ?? report.days.first?.date)
                    Button { selected = day.date } label: {
                        VStack(spacing: 6) {
                            Text(String(day.total)).font(.caption.bold()).monospacedDigit()
                            RoundedRectangle(cornerRadius: 4).fill(chosen ? Color.teal : Color.teal.opacity(0.3))
                                .frame(height: max(3, 68 * CGFloat(day.total) / CGFloat(peak)))
                            Text(String(day.date.suffix(5))).font(.caption2).minimumScaleFactor(0.6)
                        }.frame(maxWidth: .infinity).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    .accessibilityLabel("\(day.date) 使用 \(day.total) 次")
                }
            }.padding(.vertical, 5)
            if let day = report.days.first(where: { $0.date == selected }) ?? report.days.first {
                LabeledContent(day.date, value: "\(day.total) 次")
                Text("记忆 \(day.memory) · 反思 \(day.reflection) · 研究 \(day.research)").font(.subheadline)
                Text("其中资料库 \(day.library)，联网 \(day.web)，Codex \(day.codex) 回合。").font(.caption)
                LabeledContent("使用或预留时间", value: String(format: "%.1f 秒", Double(day.elapsed_ms) / 1000))
                if day.amount_micro > 0 { LabeledContent("人民币记账与预留", value: day.cost) }
                if let dollars = day.usd_micro, dollars > 0 {
                    LabeledContent("美元记账与预留", value: String(format: "$%.6f", Double(dollars) / 1_000_000))
                }
                if day.unknown + day.reserved > 0 {
                    Text("待核对 \(day.unknown) 次，预留 \(day.reserved) 次。").foregroundStyle(.orange)
                }
            }
        } header: { Text("近七天 · 后台额度") } footer: { Text("点选日期可查看当日明细，按北京时间结算。") }
    }
}
