import SwiftUI

extension ExpenseKind {
    var tint: Color {
        switch self {
        case .food: .orange
        case .transport: .blue
        case .daily: .purple
        case .home: .teal
        case .fun: .pink
        case .health: .red
        case .study: .indigo
        case .other: .gray
        }
    }
}

struct TodayView: View {
    @EnvironmentObject private var day: DayModel
    @EnvironmentObject private var agenda: AgendaModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var removing: Expense?
    @State private var showBreakdown = false

    private var header: String {
        if day.offset == 0 { return day.period.label(0) }
        let cal = BookPeriod.calendar
        let span = day.interval
        let pretty = Date.FormatStyle().year().month().day().locale(Locale(identifier: "zh_CN"))
        if day.period == .month {
            return span.start.formatted(.dateTime.year().month().locale(Locale(identifier: "zh_CN")))
        }
        if day.period == .week {
            let end = cal.date(byAdding: .day, value: -1, to: span.end) ?? span.end
            return span.start.formatted(pretty) + " 至 " + end.formatted(.dateTime.month().day().locale(Locale(identifier: "zh_CN")))
        }
        return span.start.formatted(pretty)
    }

    var body: some View {
        List {
            AgendaSection()
            Section {
                ExpenseOverview(header: header, showBreakdown: $showBreakdown)
            }.listRowInsets(EdgeInsets())
            Section {
                ActivityLink()
                PaymentInboxLink()
                BookSettingsLink()
                NavigationLink {
                    ReminderCheckView()
                } label: {
                    Label("手表提醒测试", systemImage: "applewatch")
                }.accessibilityIdentifier("reminderCheck")
            }
            if let error = day.issue {
                Section {
                    Text(error).foregroundStyle(.red)
                    Button("再试一次") { Task { await day.refresh(); await agenda.refresh() } }
                }
            }
            if showBreakdown && !day.spending.groups.isEmpty {
                Section("分类统计") {
                    ForEach(day.spending.groups) { group in
                        HStack {
                            Label(group.kind.rawValue, systemImage: group.kind.icon).foregroundStyle(group.kind.tint)
                            Spacer()
                            Text("\(group.count) 笔").font(.caption).foregroundStyle(.secondary)
                            Text(Yuan.display(group.fen)).monospacedDigit()
                        }
                    }
                }
            }
            Section {
                if day.expenses.isEmpty && day.issue == nil {
                    ContentUnavailableView {
                        Label("还没有支出", systemImage: "list.bullet.rectangle")
                    } description: {
                        Text("可以直接记一笔，也可以在聊天里说「午饭 25 元，地铁 3 元」。")
                    } actions: {
                        Button("记一笔") { add() }.buttonStyle(.borderedProminent)
                    }
                } else {
                    ForEach(day.expenses) { item in
                        Button { day.sheet = ExpenseDraft(entries: [item]) } label: { ExpenseRow(item: item) }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("expenseRow")
                            .swipeActions {
                                Button("删除", role: .destructive) { removing = item }
                            }
                    }
                    if day.displayed < day.spending.count {
                        if day.displayed < 1000 {
                            Button("加载更多明细") { day.displayed = min(day.displayed + 50, 1000) }
                        } else { Text("金额含全部记录。可切换到更短的日期范围查看明细。").font(.caption) }
                    }
                }
            } header: { Text("支出明细") } footer: {
                Label("点右上角扫描图标选择付款截图，在本机识别后确认入账。", systemImage: "doc.text.viewfinder")
                    .font(.caption)
            }
        }
        .navigationTitle("今日")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button { day.sticker = StickerPrompt(text: "") } label: {
                    Label("做表情包", systemImage: "face.smiling")
                }.accessibilityIdentifier("makeSticker")
            }
            ToolbarItem(placement: .topBarTrailing) { ReceiptPicker() }
            ToolbarItem(placement: .topBarTrailing) {
                Button { add() } label: { Label("记一笔", systemImage: "plus") }
                    .accessibilityIdentifier("addExpense")
            }
        }
        .task(id: "\(day.period.rawValue)-\(day.offset)-\(day.displayed)") { await day.refresh() }
        .task { await agenda.refresh() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await day.refresh(); await agenda.refresh() } }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
            Task { await day.refresh(); await agenda.refresh() }
        }
        .refreshable { await day.refresh(); await agenda.refresh() }
        .confirmationDialog("确定删除这笔支出？", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { entry in
            Button("删除 \(entry.title) · \(Yuan.display(entry.fen))", role: .destructive) {
                Task { await day.remove(entry) }
            }
        }
    }

    private func add() {
        let date = day.offset == 0 ? Date() : day.interval.start.addingTimeInterval(12 * 3600)
        day.sheet = ExpenseDraft(entries: [Expense(date: date)])
    }
}

private struct ExpenseOverview: View {
    @EnvironmentObject private var day: DayModel
    let header: String
    @Binding var showBreakdown: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            Picker("统计周期", selection: Binding(get: { day.period }, set: { day.choose($0) })) {
                ForEach(BookPeriod.allCases) { p in Text(p.rawValue).tag(p) }
            }.pickerStyle(.segmented)
            HStack {
                Button { day.choose(day.period, offset: day.offset - 1) } label: {
                    Image(systemName: "chevron.left").frame(width: 28, height: 32)
                }.accessibilityLabel("上一\(day.period.rawValue)").disabled(day.offset <= -360)
                Spacer()
                Button(header) { day.choose(day.period) }.font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary).accessibilityHint("轻点回到当前周期")
                Spacer()
                Button { day.choose(day.period, offset: day.offset + 1) } label: {
                    Image(systemName: "chevron.right").frame(width: 28, height: 32)
                }.accessibilityLabel("下一\(day.period.rawValue)").disabled(day.offset >= 0)
            }.buttonStyle(.borderless)
            HStack(alignment: .lastTextBaseline) {
                Text("¥ " + Yuan.text(day.spending.fen))
                    .font(.system(size: 37, weight: .semibold, design: .rounded)).monospacedDigit()
                    .minimumScaleFactor(0.5).lineLimit(1).accessibilityIdentifier("expenseTotal")
                Spacer()
                Text("\(day.spending.count) 笔").font(.subheadline).foregroundStyle(.secondary)
            }
            if day.spending.count > 0 {
                GeometryReader { area in
                    HStack(spacing: 0) {
                        ForEach(day.spending.groups) { group in
                            Rectangle().fill(group.kind.tint)
                                .frame(width: area.size.width * CGFloat(group.fen) / CGFloat(max(day.spending.fen, 1)))
                        }
                    }.clipShape(Capsule())
                }.frame(height: 9).accessibilityHidden(true)
                Button {
                    withAnimation { showBreakdown.toggle() }
                } label: {
                    HStack {
                        if let first = day.spending.groups.first {
                            Image(systemName: first.kind.icon).foregroundStyle(first.kind.tint)
                            Text("\(first.kind.rawValue)最多，\(Yuan.display(first.fen))")
                        }
                        Spacer()
                        Label("分类", systemImage: showBreakdown ? "chevron.up" : "chevron.down")
                    }.font(.subheadline)
                }.buttonStyle(.borderless)
            }
        }.padding(18)
        .background(.linearGradient(colors: [.teal.opacity(0.12), .blue.opacity(0.035)], startPoint: .topLeading, endPoint: .bottomTrailing))
    }
}

private struct ExpenseRow: View {
    let item: Expense
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: item.kind.icon).foregroundStyle(item.kind.tint)
                .frame(width: 39, height: 39).background(item.kind.tint.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title).lineLimit(2)
                Text("\(item.kind.rawValue) · \(item.channelLabel) · \(item.date.formatted(.dateTime.month().day().hour().minute()))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text("¥" + Yuan.text(item.fen)).font(.headline.monospacedDigit()).minimumScaleFactor(0.6)
        }.contentShape(Rectangle()).padding(.vertical, 2)
    }
}
