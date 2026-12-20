import SwiftUI

@MainActor
final class BookCoordinator: ObservableObject {
    @Published private(set) var state = MirrorStatus()
    @Published private(set) var conflicts = [BookConflict]()
    @Published private(set) var syncing = false
    @Published private(set) var editing = false
    @Published var issue: String?
    @Published var refreshID = UUID()
    private var generation = UUID()

    func status(_ model: AssistantModel) -> String {
        if !state.attached { return "仅本机" }
        if state.binding != model.bookBinding { return "已绑定其他电脑" }
        if !state.enabled { return "传输已暂停" }
        if state.conflicts > 0 { return "\(state.conflicts) 笔待核对" }
        if syncing { return "正在同步" }
        if state.pending > 0 { return "\(state.pending) 项待同步" }
        if !model.isConnected { return "等待连接" }
        if issue != nil { return "同步未完成" }
        return state.verified != nil ? "已同步" : "等待核对"
    }
    private func reload(_ book: DayBook, generation expected: UUID) async throws {
        let snapshot = try await book.mirrorStatus()
        let pairs: [BookConflict]
        if let binding = snapshot.binding, snapshot.conflicts > 0 {
            pairs = try await book.conflicts(binding: binding)
        } else { pairs = [] }
        guard generation == expected else { return }
        state = snapshot
        conflicts = pairs
    }

    func synchronize(_ day: DayModel, binding: String?, api: (any CompanionTransport)?) async {
        let token = UUID()
        generation = token
        syncing = false
        defer { if token == generation { syncing = false } }
        do {
            try await reload(day.book, generation: token)
            guard !Task.isCancelled, token == generation, state.enabled, let api, let binding,
                  state.binding == binding, !editing else { return }
            let worker = BookReplicator(book: day.book, remote: CompanionBook(api: api))
            syncing = true
            issue = nil
            // Coalesce sequential saves, then drain at a bounded rate. Only
            // runs while the app is active. There is no background polling.
            try await Task.sleep(for: .milliseconds(350))
            for page in 0..<40 {
                let start = state
                let count = try await worker.exchange(for: binding)
                try Task.checkCancellation()
                guard generation == token else { return }
                if count > 0 { await day.refresh() }
                try await reload(day.book, generation: token)
                guard generation == token && state.enabled else { return }
                if state.verified != nil && state.pending == 0 { return }
                if state.cursor == start.cursor && state.pending == start.pending { return }
                if state.conflicts > 0 && state.pending <= state.conflicts { return }
                if page < 39 { try await Task.sleep(for: .seconds(7)) }
            }
        } catch is CancellationError { return }
        catch MirrorError.disabled { return }
        catch {
            guard !Task.isCancelled && token == generation else { return }
            issue = error.localizedDescription
            try? await reload(day.book, generation: token)
            if token == generation { await day.refresh() }
        }
    }

    func update(_ day: DayModel, action: BookAction) async {
        guard !editing else { return }
        editing = true
        let token = UUID()
        generation = token
        syncing = false
        issue = nil
        defer { editing = false }
        do {
            switch action {
            case .enable(let binding): try await day.book.enableMirror(binding: binding)
            case .pause(let binding): try await day.book.pauseMirror(binding: binding)
            case .detach(let binding): try await day.book.pauseMirror(binding: binding, detach: true)
            case .resolve(let binding, let pair, let local):
                try await day.book.choose(pair, usePhone: local, binding: binding)
                await day.refresh()
            }
            try await reload(day.book, generation: token)
            refreshID = UUID()
        } catch { issue = error.localizedDescription }
    }
}

enum BookAction {
    case enable(String), pause(String), detach(String), resolve(String, BookConflict, Bool)
    var title: String {
        switch self {
        case .enable: "允许同步这本账？"
        case .pause: "暂停传输？"
        case .detach: "解除账本绑定？"
        case .resolve(_,_,let local): local ? "保留手机的版本？" : "采用电脑的版本？"
        }
    }
    var explanation: String {
        switch self {
        case .enable:
            return "首次开启会把本机现有支出同步到当前配对电脑。之后在 App 前台同步用途、金额、分类、时间、记账方式和删除操作。支付渠道字段、图片和录音不会上传。写在用途里的内容仍会同步。"
        case .pause:
            return "停止新传输。本机仍会记录待同步的更改，恢复后继续。已经发出的请求可能已到达电脑。"
        case .detach:
            return "保留本机当前支出和电脑已有副本，清除这台手机上的同步进度、待发队列和冲突副本。不会删除电脑上的数据。"
        case .resolve(_, let conflict, let local):
            if local ? conflict.local == nil : conflict.remote.deleted {
                return "选中的版本已删除这笔支出。确认后会同步删除并清除本地更正历史。"
            }
            return "用选中的内容解决当前冲突。另一份未同步的修改将被替换。保留支出时沿用手机上的支付渠道。"
        }
    }
}

private struct SyncTriggerKey: Equatable {
    let binding: String?
    let live: Bool
    let revision, manual: UUID
}

struct BookSyncTrigger: View {
    @Environment(\.scenePhase) private var scene
    @EnvironmentObject private var model: AssistantModel
    @EnvironmentObject private var day: DayModel
    @EnvironmentObject private var mirror: BookCoordinator
    var body: some View {
        let key = SyncTriggerKey(binding: model.bookBinding, live: model.isConnected && model.supportsBook && scene == .active,
                                 revision: day.changed, manual: mirror.refreshID)
        Color.clear.task(id: key) {
            await mirror.synchronize(day, binding: key.binding, api: key.live ? model.api : nil)
        }
    }
}

struct BookSettingsLink: View {
    @EnvironmentObject private var mirror: BookCoordinator
    @EnvironmentObject private var model: AssistantModel
    var body: some View {
        NavigationLink {
            BookSettings()
        } label: {
            LabeledContent {
                Text(mirror.status(model)).font(.subheadline)
            } label: {
                Label("同步与备份", systemImage: "arrow.triangle.2.circlepath")
            }
        }.accessibilityIdentifier("bookSettings")
    }
}

private struct BookSettings: View {
    @EnvironmentObject private var model: AssistantModel
    @EnvironmentObject private var day: DayModel
    @EnvironmentObject private var mirror: BookCoordinator
    @State private var action: BookAction?
    var body: some View {
        Form {
            Section {
                NavigationLink { ArchiveView() } label: {
                    Label("加密备份与恢复", systemImage: "lock.doc")
                }.accessibilityIdentifier("archiveBook")
            }
            Section {
                LabeledContent("当前状态", value: mirror.status(model))
                if let issue = mirror.issue { Text(issue).foregroundStyle(.red) }
                if let bound = mirror.state.binding {
                    LabeledContent("待同步操作", value: "\(mirror.state.pending)")
                    if let verified = mirror.state.verified {
                        LabeledContent("上次核对", value: verified.formatted(date: .abbreviated, time: .shortened))
                    }
                    if mirror.state.enabled {
                        Button("暂停传输") { action = .pause(bound) }
                        if model.bookBinding == bound {
                            Button("立即核对") { mirror.refreshID = UUID() }
                                .disabled(mirror.syncing || !model.isConnected || !model.supportsBook)
                        }
                    } else if bound == model.bookBinding {
                        Button("恢复传输") { action = .enable(bound) }.disabled(!model.isConnected || !model.supportsBook)
                    }
                    Button("解除本机账本绑定", role: .destructive) { action = .detach(bound) }
                } else if let binding = model.bookBinding, model.supportsBook && model.isConnected {
                    Button("开启与这台电脑的同步") { action = .enable(binding) }
                        .accessibilityIdentifier("enableBookSync")
                } else {
                    Text("连接支持账本同步的电脑后可以开启。记账和统计随时可离线使用。")
                }
            } footer: {
                Text("默认只保存在手机。同步按配对身份隔离，账本不会自动进入模型、记忆或 Dreaming。行程和闹钟仍由本机管理。")
            }
            if let binding = mirror.state.binding, binding == model.bookBinding, mirror.state.conflicts > 0 {
                Section {
                    ForEach(mirror.conflicts) { pair in
                        VStack(alignment: .leading, spacing: 10) {
                            Text("手机 · " + description(pair.local)).font(.subheadline)
                            Text("电脑 · " + description(try? pair.remote.entry?.item(id: pair.id, revision: 1))).font(.subheadline)
                            HStack {
                                Button("保留手机") { action = .resolve(binding, pair, true) }
                                Spacer()
                                Button("采用电脑") { action = .resolve(binding, pair, false) }
                            }.buttonStyle(.borderless)
                        }
                    }
                } header: { Text("两边都发生了改动") } footer: {
                    Text("一次最多显示 20 笔。你选择前会保留两个版本，其他支出可继续同步。")
                }
            }
        }
        .disabled(mirror.editing)
        .navigationTitle("同步与备份")
        .onChange(of: model.bookBinding) { _, _ in action = nil }
        .alert(action?.title ?? "核对操作", isPresented: Binding(get: { action != nil }, set: { if !$0 { action = nil } }),
               presenting: action) { current in
            Button("确认") { Task { await mirror.update(day, action: current) } }
            Button("取消", role: .cancel) {}
        } message: { current in Text(current.explanation) }
    }
    private func description(_ item: Expense?) -> String {
        guard let item else { return "已删除" }
        return "\(item.title) · \(Yuan.display(item.fen)) · \(item.kind.rawValue) · \(item.date.formatted(date: .abbreviated, time: .shortened))"
    }
}
