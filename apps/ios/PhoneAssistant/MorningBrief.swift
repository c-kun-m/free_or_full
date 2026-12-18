import SwiftUI

struct BriefingPlan: Equatable, Sendable {
    var enabled = false
    var start = 7
    var end = 11
    var agenda = true
    var spending = false
    var dreams = true

    func allows(_ date: Date, previous: Date?, calendar: Calendar = BookPeriod.calendar) -> Bool {
        guard enabled, agenda || spending || dreams, (0..<24).contains(start),
              (1...24).contains(end), start < end else { return false }
        if let previous, calendar.isDate(previous, inSameDayAs: date) || previous > date { return false }
        return (start..<end).contains(calendar.component(.hour, from: date))
    }
}

struct MorningBrief: Equatable, Sendable {
    var next: String?
    var spent: String?
    var dream: String?
    var warnings = [String]()
    var lines: [String] { [next, spent, dream].compactMap { $0 } }

    mutating func include(_ report: DreamReport, previous: Date?) {
        // Count only still-actionable work from a recent successful batch.
        // A reconnect or a manually checked old report cannot create a new card.
        let cutoff = max(report.generated_ms - 86_400_000, Int64((previous?.timeIntervalSince1970 ?? 0) * 1000))
        let fresh = report.runs.filter {
            $0.status == "succeeded" && $0.ended_ms > cutoff && $0.ended_ms <= report.generated_ms &&
                ($0.memory_state == "pending" || $0.suggestions > 0 || $0.changes > 0)
        }
        guard report.reviewCount > 0, !fresh.isEmpty else { return }
        dream = "有新的整理成果。" + report.summary
    }

    static func build(at date: Date, plan: BriefingPlan, previous: Date?, book: DayBook,
                      api: (any CompanionTransport)?) async -> Self {
        var result = Self()
        if plan.agenda {
            do {
                let interval = BookPeriod.day.interval(at: date)
                let entries = try await book.list(AgendaItem.self, limit: 1000)
                let times = entries.compactMap { $0.occurrence(in: interval) }.filter { $0 > date }
                if let first = times.min() {
                    result.next = "今天还有 \(times.count) 项行程，下一项在 \(first.formatted(date: .omitted, time: .shortened))。"
                }
            } catch { result.warnings.append("暂时无法读取行程。") }
        }
        if plan.spending {
            do {
                let total = try await book.spending(BookPeriod.day.interval(at: date, offset: -1))
                if total.count > 0 {
                    result.spent = "昨天记录了 \(total.count) 笔支出，合计 \(Yuan.display(total.fen))。"
                }
            } catch { result.warnings.append("暂时无法读取账本。") }
        }
        if plan.dreams && !Task.isCancelled {
            if let api {
                do { result.include(try await api.get("v2/dreams/report", as: DreamReport.self), previous: previous) }
                catch { result.warnings.append("暂时无法读取整理报告。") }
            } else { result.warnings.append("连接电脑后可查看整理成果。") }
        }
        return result
    }
}

private struct BriefingPreferences: DynamicProperty {
    @AppStorage("pa.brief.enabled") var enabled = false
    @AppStorage("pa.brief.start") var start = 7
    @AppStorage("pa.brief.end") var end = 11
    @AppStorage("pa.brief.agenda") var agenda = true
    @AppStorage("pa.brief.spending") var spending = false
    @AppStorage("pa.brief.dreams") var dreams = true
    @AppStorage("pa.brief.last") var last = 0.0
    var plan: BriefingPlan {
        BriefingPlan(enabled: enabled, start: start, end: end, agenda: agenda, spending: spending, dreams: dreams)
    }
}

private struct BriefingKey: Equatable {
    let active, connected: Bool
    let generation: Int
    let plan: BriefingPlan
    let revision: UUID
}

struct BriefingTrigger: View {
    @EnvironmentObject private var model: AssistantModel
    @EnvironmentObject private var day: DayModel
    @Environment(\.scenePhase) private var scene
    private var prefs = BriefingPreferences()
    let foreground: Bool
    @Binding var card: MorningBrief?
    init(foreground: Bool, card: Binding<MorningBrief?>) {
        self.foreground = foreground
        _card = card
    }
    private var key: BriefingKey {
        BriefingKey(active: foreground && scene == .active && model.didRestore,
                    connected: model.isConnected, generation: model.connectionGeneration,
                    plan: prefs.plan, revision: day.changed)
    }

    var body: some View {
        Color.clear
        .task(id: key) {
            card = nil
            let settings = prefs.plan
            let now = Date()
            let last = prefs.last > 0 ? Date(timeIntervalSince1970: prefs.last) : nil
            guard key.active, settings.allows(now, previous: last) else { return }
            if settings.dreams && !model.isConnected {
                // Allow a cold-start connection a short head start. The key
                // changes and cancels this task as soon as pairing completes.
                try? await Task.sleep(for: .milliseconds(650))
            }
            guard !Task.isCancelled else { return }
            let available = model.isConnected && model.hasMemory ? model.api : nil
            let brief = await MorningBrief.build(at: now, plan: settings, previous: last, book: day.book, api: available)
            guard !Task.isCancelled, key.active, !brief.lines.isEmpty, prefs.plan == settings,
                  settings.allows(Date(), previous: last) else { return }
            prefs.last = now.timeIntervalSince1970
            card = brief
            let expiry = BookPeriod.calendar.date(bySettingHour: settings.end % 24, minute: 0, second: 0, of: now)
            let remaining = settings.end == 24 ? BookPeriod.day.interval(at: now).end.timeIntervalSince(now) :
                (expiry?.timeIntervalSince(now) ?? 0)
            try? await Task.sleep(for: .seconds(min(3600, max(1, remaining))))
            if !Task.isCancelled { card = nil }
        }
    }
}

struct BriefingCard: View {
    @Binding var card: MorningBrief?
    @Binding var tab: Int

    var body: some View {
        Group {
            if let card {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Label("今日简报", systemImage: "sunrise.fill").font(.headline)
                            Spacer()
                            Button("收起", systemImage: "xmark") { self.card = nil }
                                .labelStyle(.iconOnly).foregroundStyle(.secondary)
                        }
                        ForEach(card.lines, id: \.self) { line in Text(line).font(.subheadline) }
                        HStack {
                            if card.next != nil || card.spent != nil { Button("打开今日") { tab = 1 } }
                            if card.dream != nil { Button("查看管家") { tab = 3 } }
                        }
                    }.padding(.vertical, 4)
                }
            }
        }
    }
}

struct BriefingSettings: View {
    @EnvironmentObject private var model: AssistantModel
    @EnvironmentObject private var day: DayModel
    private var prefs = BriefingPreferences()
    @State private var preview: MorningBrief?
    @State private var loading = false
    var body: some View {
        Form {
            Section {
                Toggle("每天打开聊天时显示简报", isOn: prefs.$enabled)
                    .accessibilityIdentifier("showBrief")
                if prefs.enabled {
                    Stepper("最早 \(prefs.start) 点", value: prefs.$start, in: 0...(prefs.end - 1))
                    Stepper("\(prefs.end) 点后停止", value: prefs.$end, in: (prefs.start + 1)...24)
                }
            } footer: {
                Text("按手机本地时间，有新内容时每天最多显示一次。简报只在 App 内展示，不发系统通知，不自动朗读。")
            }
            Section {
                Toggle("今天的行程数量和下一项时间", isOn: prefs.$agenda)
                Toggle("昨天的支出总额", isOn: prefs.$spending)
                Toggle("最近 24 小时的新整理成果", isOn: prefs.$dreams)
            } footer: {
                Text("行程和账本只在本机统计。连接电脑时读取现有的整理报告，不启动模型或新任务。")
            }
            Section("预览") {
                Button("查看今天的简报") { loading = true }
                    .disabled(loading || (!prefs.agenda && !prefs.spending && !prefs.dreams))
                if loading { ProgressView() }
                if let preview {
                    if preview.lines.isEmpty { Text("目前没有新内容。").foregroundStyle(.secondary) }
                    ForEach(preview.lines, id: \.self) { Text($0) }
                    ForEach(preview.warnings, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
        .navigationTitle("今日简报")
        .onChange(of: prefs.plan) { _, _ in preview = nil; loading = false }
        .task(id: loading) {
            guard loading else { return }
            let data = await MorningBrief.build(at: Date(), plan: prefs.plan, previous: nil, book: day.book,
                                                api: model.isConnected && model.hasMemory ? model.api : nil)
            if !Task.isCancelled { preview = data; loading = false }
        }
    }
}
