import SwiftUI

struct PaymentInboxLink: View {
    @EnvironmentObject private var day: DayModel
    @Environment(\.scenePhase) private var scene
    @State private var count = 0

    var body: some View {
        NavigationLink {
            PaymentInboxView()
        } label: {
            HStack {
                Label("交易线索", systemImage: "tray")
                Spacer()
                if count > 0 {
                    Text("共 \(count) 条待核对").font(.subheadline).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityIdentifier("paymentInbox")
        .task(id: day.changed) { await refresh() }
        .onChange(of: scene) { _, new in if new == .active { Task { await refresh() } } }
        .onReceive(NotificationCenter.default.publisher(for: .paymentInboxChanged)) { _ in
            Task { await refresh() }
        }
    }

    private func refresh() async { count = (try? await day.book.paymentCount()) ?? 0 }
}

struct PaymentInboxView: View {
    let window: PaymentWindow?
    @Environment(\.dismiss) private var dismiss
    @State private var reviewDraft: ExpenseDraft?
    @State private var request = UUID()

    init(window: PaymentWindow? = nil) { self.window = window }

    @EnvironmentObject private var day: DayModel
    @Environment(\.scenePhase) private var scene
    @State private var inbox = PaymentInbox()
    @State private var busy = false
    @State private var error: String?
    @State private var reset = false
    @State private var discard: PaymentItem?
    @State private var filter = PaymentInbox.Filter.all
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        ScrollViewReader { proxy in
            contents.toolbar {
                if window == nil && !inbox.items.isEmpty {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("来源") {
                            withAnimation { proxy.scrollTo("paymentSources", anchor: .top) }
                        }
                        .accessibilityLabel("查看来源与接收情况")
                        .accessibilityIdentifier("jumpToPaymentSources")
                    }
                }
            }
        }
    }

    private var filters: some View {
        Picker("线索类型", selection: $filter) {
            ForEach(PaymentInbox.Filter.allCases, id: \.self) { option in
                Text(option.rawValue).tag(option)
            }
        }
    }

    private var contents: some View {
        let visible = inbox.items(matching: filter)
        return List {
            if let window {
                Section {
                    Label(window.channel.label, systemImage: window.channel.icon)
                        .font(.headline).accessibilityIdentifier("paymentWindowChannel")
                    Text(window.dateLabel)
                        .font(.caption).foregroundStyle(.secondary)
                    Text("按通知时间筛选，缺失时用接收时间。尚未分类，不计入支出。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let error {
                Section {
                    Text(error).foregroundStyle(.red)
                    Button("重试") { Task { await refresh() } }
                }
            }
            Section {
                if inbox.items.isEmpty {
                    Label("暂无待核对线索", systemImage: "tray").foregroundStyle(.secondary)
                        .accessibilityIdentifier("paymentEmpty")
                    if window != nil {
                        Button("返回查看结果") { dismiss() }
                            .accessibilityIdentifier("leavePaymentReview")
                    }
                } else {
                    if typeSize.isAccessibilitySize { filters.pickerStyle(.menu) }
                    else { filters.pickerStyle(.segmented) }
                    if visible.isEmpty {
                        Text("暂无此类线索").foregroundStyle(.secondary)
                    }
                }
                if filter == .all || filter == .ready, let batch = inbox.batchDraft {
                    Button("集中核对 \(batch.entries.count) 笔支出", systemImage: "checklist") {
                        reviewDraft = batch
                    }
                    .accessibilityIdentifier("reviewPaymentBatch")
                    .disabled(busy)
                }
                ForEach(visible) { item in row(item) }
            } header: {
                Text(filter == .all ? "待核对 · \(inbox.items.count)" :
                        "待核对 · \(visible.count) / \(inbox.items.count)")
                    .accessibilityIdentifier("paymentFilteredCount")
            } footer: {
                Text("只在你核对并保存支出后计入统计。退款留作核对，不会自动冲销。最多保留 \(DayBook.paymentLimit) 条待核对线索。")
            }
            if window == nil { settings }
        }
        .navigationTitle(window == nil ? "交易线索" : "核对交易")
        .sheet(item: $reviewDraft) { draft in ExpenseEditor(draft: draft) }
        .navigationBarTitleDisplayMode(.inline)
        .task(id: day.changed) { await refresh() }
        .refreshable { await refresh() }
        .onChange(of: scene) { _, new in if new == .active { Task { await refresh() } } }
        .onReceive(NotificationCenter.default.publisher(for: .paymentInboxChanged)) { _ in
            Task { await refresh() }
        }
        .confirmationDialog("清空后无法恢复", isPresented: $reset, titleVisibility: .visible) {
            Button("停用并清空", role: .destructive) { update { try await day.book.clearPayments() } }
        } message: {
            Text("删除待核对线索、计数和去重标记，保留已保存的支出。请另行停用系统快捷指令。")
        }
        .confirmationDialog("忽略这条线索？", isPresented: Binding(
            get: { discard != nil }, set: { if !$0 { discard = nil } }
        ), presenting: discard) { item in
            Button("确认忽略", role: .destructive) { update { try await day.book.dismissPayment(item.id) } }
        } message: { _ in Text("不会修改已保存的支出。") }
    }

    @ViewBuilder private var settings: some View {
        Section {
            ForEach(PaymentSource.allCases) { source in
                let stats = inbox.stats[source] ?? PaymentStats()
                Toggle(isOn: Binding(get: { stats.enabled }, set: { enabled in
                    update { try await day.book.setPaymentSource(source, enabled: enabled) }
                })) {
                    Text(source.label)
                    if stats.received > 0 {
                        Text("接收 \(stats.received) 次 · 生成 \(stats.accepted) 条 · 重放 \(stats.replayed) 次")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("paymentSource-" + source.rawValue)
                .disabled(busy || error != nil)
                if stats.received > stats.accepted + stats.replayed {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("\(source.label) · 未生成线索")
                        if stats.noBody > 0 {
                            Text("正文为空 \(stats.noBody) 次。检查「通知正文」是否关联了通知内容。")
                                .accessibilityIdentifier("missingPaymentBody-" + source.rawValue)
                        }
                        if stats.headerMismatch > 0 {
                            Text("支付标题未匹配 \(stats.headerMismatch) 次。请先过滤聊天，核对标题和副标题。")
                                .accessibilityIdentifier("paymentHeaderMismatch")
                        }
                        Text("未匹配 \(stats.ignored) 次 · 缺少金额 \(stats.missing) 次 · 有歧义 \(stats.ambiguous) 次")
                        if stats.overLimit > 0 {
                            Text("有 \(stats.overLimit) 次因收件箱已满而未保存，请对照账单核对。")
                                .foregroundStyle(.orange)
                        }
                    }.font(.caption).foregroundStyle(.secondary)
                }
            }
            NavigationLink("如何设置通知自动化") { PaymentSetupView() }
                .accessibilityIdentifier("paymentSetup")
        } header: {
            Text("允许接收")
        } footer: {
            Text("还需在快捷指令中设置自动化。计数只反映本机能处理的投递次数。停用来源保留已有线索。")
        }
        .id("paymentSources")
        Section {
            Button("停用并清空交易线索", role: .destructive) { reset = true }
                .disabled(busy)
        } footer: {
            Text("不保存通知原文。待核对线索只留在本机，不进入备份、电脑同步或模型。已确认支出遵循账本的同步设置。支付渠道随加密备份保存，不通过账本同步。")
        }
    }

    private func row(_ item: PaymentItem) -> some View {
        let debit = item.match.direction == .debit
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(debit ? "扣款" : "退款", systemImage: debit ? "arrow.up.right" : "arrow.uturn.left")
                    .foregroundStyle(debit ? Color.primary : .teal)
                Spacer()
                Text(Yuan.display(item.match.fen)).font(.headline).monospacedDigit()
            }
            let date = item.date.formatted(.dateTime.year().month().day().hour().minute().locale(Locale(identifier: "zh_CN")))
            Text("\(item.origin) · \(item.hasNotificationDate ? "通知" : "接收")于 \(date)")
                .font(.caption).foregroundStyle(.secondary)
            if item.possibleDuplicate {
                Label("两分钟内另有同金额记录，请核对是否重复", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            HStack {
                if let draft = item.draft {
                    Button("核对支出") { reviewDraft = draft }.buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("reviewPayment")
                }
                Spacer()
                Button("忽略") { discard = item }.buttonStyle(.borderless)
            }.controlSize(.small).disabled(busy)
        }.padding(.vertical, 4)
    }

    private func refresh() async {
        let token = UUID()
        request = token
        do {
            let snapshot = try await day.book.paymentInbox().within(window)
            guard !Task.isCancelled, request == token else { return }
            inbox = snapshot
            if snapshot.items.isEmpty { filter = .all }
            error = nil
        } catch {
            guard !Task.isCancelled, request == token else { return }
            inbox = PaymentInbox()
            self.error = error.localizedDescription
        }
    }

    private func update(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await action()
                NotificationCenter.default.post(name: .paymentInboxChanged, object: nil)
                await refresh()
            } catch {
                await refresh()
                self.error = error.localizedDescription
            }
        }
    }
}

private struct PaymentSetupView: View {
    var body: some View {
        List {
            Section("1  选择通知来源") {
                Text("先在「交易线索」开启一个来源。iOS 27 及以上，在「快捷指令」中创建通知自动化。银行和微信各建一条，只选择对应 App。")
                Text("微信请用标题或副标题限定为「微信支付」等支付通知。请勿传入全部聊天。银行请限定为动账通知。")
            }
            Section("2  添加「接收交易线索」") {
                Text("选择对应的来源，把通知的正文、标题、副标题分别传给同名参数。微信需要匹配支付标题。如果可用，再传通知时间。")
                Text("投递编号一般留空。只有上游提供每次重试都相同且每笔独立的 UUID 时才填写。请勿填固定值、订单号或卡号。")
            }
            Section("3  先试一次，不留线索") {
                Text("在动作里打开「仅检查，不保存」。手动测试可用虚构标题「微信支付」和正文「实付 25.00 元」。查看动作结果，应提示识别为支出。")
                Text("检查模式只验证本次输入，不计数、不记账，也无法验证真实通知能否到达。测试后换回通知变量，关闭「仅检查，不保存」。")
                    .accessibilityIdentifier("paymentCheckOnlyHelp")
            }
            Section("4  检查接收情况") {
                Text("按系统提供的选项选择立即运行并确认权限。回到「交易线索」查看接收和未匹配次数。若没有计数，先核对来源、触发条件、检查模式和系统权限。")
                Text("没有系统通知、金额被隐藏或设备锁定时可能漏记。即使开启锁定运行，受保护的数据仍可能不可用。请定期与真实账单核对。")
            }
        }
        .navigationTitle("通知自动化")
        .navigationBarTitleDisplayMode(.inline)
    }
}
