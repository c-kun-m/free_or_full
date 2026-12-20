import SwiftUI
import Charts

struct ActivityLink: View {
    @EnvironmentObject private var day: DayModel
    var body: some View {
        NavigationLink(value: TodayDestination.activities) {
            Label("事项统计", systemImage: "chart.bar.xaxis")
        }.accessibilityIdentifier("activityDashboard")
    }
}

struct ActivityDashboard: View {
    @EnvironmentObject private var day: DayModel
    @Environment(\.scenePhase) private var phase
    @State private var period = BookPeriod.week
    @State private var offset = 0
    @State private var selected: String?
    @State private var groups = [ActivityGroup]()
    @State private var recent = [DayActivity]()
    @State private var page = 0
    @State private var trend = [Int64]()
    @State private var issue: String?
    @State private var now = Date()
    @State private var ticket = UUID()
    @State private var titleFilter = ""
    private let pageSize = 30
    private var dates: DateInterval { period.interval(at: now, offset: offset) }
    private var end: Date { min(dates.end.addingTimeInterval(-1), now) }
    private var current: ActivityGroup? { groups.first { $0.id == selected } ?? groups.first }
    private var reloadKey: String {
        [day.activityRevision.uuidString, period.rawValue, String(offset), selected ?? "", String(page),
         titleFilter, String(phase == .active)].joined(separator: "/")
    }
    private var caption: String {
        if offset == 0 { return period.label(0) }
        let start = dates.start.formatted(.dateTime.year().month().day().locale(Locale(identifier: "zh_CN")))
        if period == .day { return start }
        return start + " 至 " + end.formatted(.dateTime.month().day().locale(Locale(identifier: "zh_CN")))
    }
    var body: some View {
        List {
            Section {
                Picker("统计范围", selection: $period) {
                    ForEach(BookPeriod.allCases) { scope in Text(scope.rawValue).tag(scope) }
                }.pickerStyle(.segmented)
                HStack {
                    Button { offset -= 1 } label: { Image(systemName: "chevron.left") }
                        .disabled(offset <= -360).accessibilityLabel("上一周期")
                    Spacer()
                    Button(caption) { offset = 0 }.font(.subheadline.bold())
                    Spacer()
                    Button { offset += 1 } label: { Image(systemName: "chevron.right") }
                        .disabled(offset == 0).accessibilityLabel("下一周期")
                }.buttonStyle(.borderless)
                if groups.count > 200 || !titleFilter.isEmpty {
                    TextField("输入完整事项名称", text: $titleFilter).autocorrectionDisabled()
                }
            }
            if let issue {
                Section { Text(issue).foregroundStyle(.red); Button("重新读取") { Task { await load() } } }
            } else if let group = current {
                Section {
                    VStack(alignment: .leading, spacing: 12) {
                        Label(group.title, systemImage: group.unit.icon).font(.headline)
                        HStack(alignment: .lastTextBaseline) {
                            Text(group.unit.display(group.amount)).font(.title.bold()).monospacedDigit()
                                .accessibilityIdentifier("activityTotal")
                            Spacer()
                            Text("\(group.count) 条记录").font(.subheadline).foregroundStyle(.secondary)
                        }
                        Text("截至 \(end.formatted(date: .numeric, time: .omitted)) 的 7 天趋势")
                            .font(.caption).foregroundStyle(.secondary)
                        if trend.count == 7 { ActivityBars(trend: trend, end: end, unit: group.unit) }
                    }.padding(.vertical, 5)
                    Button("再记一次", systemImage: "plus.circle") {
                        day.activityDraft = ActivityDraft(item: DayActivity(title: group.title, unit: group.unit, amount: 100))
                    }
                }
                Section {
                    ForEach(groups.prefix(200)) { item in
                        Button {
                            selected = item.id
                            page = 0
                        } label: {
                            HStack {
                                Image(systemName: item.id == group.id ? "checkmark.circle.fill" : item.unit.icon)
                                    .foregroundStyle(.teal).frame(width: 22)
                                Text(item.title).foregroundStyle(.primary)
                                Spacer()
                                Text(item.unit.display(item.amount)).foregroundStyle(.secondary).monospacedDigit()
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                } header: { Text("本期汇总 · 轻点查看趋势") } footer: {
                    if groups.count > 200 { Text("当前显示最近 200 类，可在上方按名称查找。") }
                }
                Section("本期明细") {
                    ForEach(recent.prefix(pageSize)) { item in
                        Button { day.activityDraft = ActivityDraft(item: item) } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.title).foregroundStyle(.primary)
                                    Text(item.date.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption).foregroundStyle(.secondary)
                                    if !item.note.isEmpty { Text(item.note).lineLimit(2).font(.caption) }
                                }
                                Spacer()
                                Text(item.unit.display(item.amount)).monospacedDigit()
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityIdentifier("activityRow")
                    }
                    if page > 0 || recent.count > pageSize {
                        HStack {
                            Button("上一页") { page -= 1 }.disabled(page == 0)
                            Spacer()
                            Text("第 \(page + 1) 页").font(.caption)
                            Spacer()
                            Button("下一页") { page += 1 }.disabled(recent.count <= pageSize)
                        }.buttonStyle(.borderless)
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("这段时间没有事项", systemImage: "checklist")
                } description: {
                    Text("在聊天中说「打卡瑜伽」或「记录跑步 3 公里」，核对保存后就能查看趋势。")
                } actions: {
                    Button("记录事项") { add() }.buttonStyle(.borderedProminent)
                }.listRowBackground(Color.clear)
            }
        }
        .navigationTitle("事项统计")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { add() } label: { Label("记录事项", systemImage: "plus") }
                    .accessibilityIdentifier("addActivity")
            }
        }
        .task(id: reloadKey) { await load() }
        .onChange(of: period) { _, _ in offset = 0; page = 0 }
        .onChange(of: offset) { _, _ in page = 0 }
        .onChange(of: titleFilter) { _, _ in page = 0 }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            Task { await load() }
        }
        .refreshable { await load() }
    }

    private func add() { day.activityDraft = ActivityDraft(item: DayActivity()) }
    private func load() async {
        let token = UUID()
        ticket = token
        guard phase == .active else { return }
        let today = Date()
        let interval = period.interval(at: today, offset: offset)
        let title = DayActivity.clean(titleFilter)
        do {
            let groupList = try await day.book.activities(interval, title: title.isEmpty ? nil : title)
            guard !Task.isCancelled, ticket == token else { return }
            let focus = groupList.first { $0.id == selected } ?? groupList.first
            var bars = [Int64]()
            if let focus {
                bars = try await day.book.activityTrend(focus, ending: min(interval.end.addingTimeInterval(-1), today))
            }
            let items = try await day.book.activityDetails(interval, title: title, limit: pageSize + 1, offset: page * pageSize)
            guard !Task.isCancelled, ticket == token else { return }
            now = today
            groups = groupList
            trend = bars
            recent = items
            if items.isEmpty && page > 0 { page -= 1 }
            issue = nil
        } catch { if !Task.isCancelled && ticket == token { issue = error.localizedDescription } }
    }
}

private struct ActivityBars: View {
    let trend: [Int64]
    let end: Date
    let unit: ActivityUnit
    var body: some View {
        Chart(trend.indices, id: \.self) { index in
            let date = BookPeriod.calendar.date(byAdding: .day, value: index - 6, to: end) ?? end
            BarMark(x: .value("日期", date, unit: .day), y: .value(unit.rawValue, Double(trend[index]) / 100))
                .foregroundStyle(.teal.gradient)
                .cornerRadius(4)
                .accessibilityLabel(date.formatted(date: .numeric, time: .omitted))
                .accessibilityValue(unit.display(trend[index]))
        }
        .chartXAxis { AxisMarks(values: .stride(by: .day)) { _ in AxisValueLabel(format: .dateTime.day()) } }
        .frame(height: 135)
    }
}
