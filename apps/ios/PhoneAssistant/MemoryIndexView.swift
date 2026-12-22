import SwiftUI

struct MemoryIndexView: View {
    @EnvironmentObject private var model: AssistantModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let generation: Int
    let target: IndexTarget?
    @State private var status: MemoryIndexStatus?
    @State private var request: IndexAction? = .refresh
    @State private var confirmation: IndexAction?
    @State private var issue: String?
    @State private var notice: String?
    @State private var lookup: LookupOffer?
    @State private var reviewed: IndexGrant?

    private struct LookupOffer: Identifiable {
        let status: MemoryIndexStatus
        let initial: String
        var id: String { status.snapshot }
    }

    private var available: Bool {
        scenePhase == .active && generation == model.connectionGeneration && model.supportsMemoryIndex &&
            model.isConnected && !model.isPairing && (target == nil || target == model.indexTarget)
    }

    var body: some View {
        List {
            if available {
                if let issue { Text(issue).foregroundStyle(.red) }
                if let notice { Text(notice).foregroundStyle(.secondary) }
                if let status {
                    overview(status)
                    if status.ready, status.can_lookup == true, request == nil {
                        Section {
                            Button("只在本地查原文", systemImage: "doc.text.magnifyingglass") {
                                guard available, self.status == status, request == nil else { return }
                                lookup = LookupOffer(status: status, initial: target == nil ? "" : model.draft)
                            }.accessibilityIdentifier("openIndexLookup")
                        } footer: {
                            Text("查看相似片段，不调用回答模型，不写入聊天记录。")
                        }
                    }
                    if let target, let grant = status.grant(for: target), request == nil {
                        grantSection(target, grant: grant, status: status)
                    }
                    controls(status)
                }
                if let request {
                    Section {
                        ProgressView(workingTitle(request))
                        if case .build = request {
                            Button("停止更新", role: .cancel) {
                                stop("已停止后续批次。请刷新以核对电脑已保存的进度。")
                            }.accessibilityIdentifier("stopMemoryIndex")
                        }
                    }
                }
                Button("刷新状态", systemImage: "arrow.clockwise") { self.request = .refresh }
                    .disabled(request != nil)
            } else {
                Text("配对、连接或所选模型发生变化。请返回，重新连接后再打开。")
            }
        }
        .navigationTitle("记忆索引")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $lookup, onDismiss: useReviewed) { offer in
            MemoryLookupView(status: offer.status, generation: generation, initial: offer.initial,
                             target: target) { grant in reviewed = grant }
        }
        .toolbar {
            if target != nil {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.accessibilityIdentifier("closeMemoryIndex")
                }
            }
        }
        .alert(confirmTitle, isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { action in
            if case .clear = action {
                Button("清除索引", role: .destructive) { start(action) }
            } else {
                Button("在电脑上更新") { start(action) }
            }
            Button("取消", role: .cancel) {}
        } message: { action in
            Text(confirmationText(action))
        }
        .task(id: request) {
            if let request { await execute(request) }
        }
        .onChange(of: available) { _, active in
            if !active { stop("连接状态已变更，请刷新。") }
        }
        .onDisappear { stop(nil) }
    }

    private func useReviewed() {
        guard let grant = reviewed else { return }
        reviewed = nil
        guard available, target == grant.target, grant.snapshot == status?.snapshot,
              grant.selection != nil, request == nil, model.pending == nil, !model.sending,
              grant.permits(model.indexTarget, draft: model.draft, supportsSelection: model.supportsMemorySelection)
        else {
            issue = "问题或连接已经改变，本次未授权。"
            return
        }
        model.nextContext = .indexed(grant)
        dismiss()
    }

    private func overview(_ s: MemoryIndexStatus) -> some View {
        Section {
            if s.overflow {
                Label("超过 \(s.capacity) 个片段，请先归档部分记忆。", systemImage: "exclamationmark.triangle")
            } else {
                LabeledContent("可用记忆", value: "\(s.eligible) 条")
                LabeledContent("已建索引", value: "\(s.indexed) / \(s.passages) 个片段")
                if s.passages > 0 {
                    ProgressView(value: Double(s.indexed), total: Double(s.passages))
                }
            }
            if !s.enabled {
                Text("电脑没有启用向量模型。启用后可建立索引，旧索引仍可在这里清除。")
            } else if let name = s.vector_model {
                LabeledContent("电脑向量模型", value: name)
                if let ranker = s.reranker { LabeledContent("相关性重排", value: ranker) }
                if s.ready {
                    Label("索引已就绪", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green).accessibilityIdentifier("memoryIndexReady")
                } else if !s.overflow {
                    Text(s.passages == 0 ? "先保存并确认一条允许分享的记忆。" : "请完成全部片段的索引后再使用混合检索。")
                        .foregroundStyle(.secondary)
                }
            }
        } footer: {
            Text("只处理已确认且允许分享的记忆。私密、仅本地、已过期及待解决冲突的内容不参与。向量保存在配对电脑上，手机不下载索引。")
        }
    }

    private func grantSection(_ recipient: IndexTarget, grant: IndexGrant, status: MemoryIndexStatus) -> some View {
        Section {
            Text(status.reranker == nil
                ? "电脑上的向量模型会处理本次问题，与关键词分别查找。"
                : "电脑上的向量模型会处理本次问题。重排模型会比较问题与最多 8 个候选片段。")
            Text((recipient.model.hasPrefix("ollama/") ? "本地对话模型 " : "云端对话模型 ") + recipient.model +
                 " 将收到问题、常规会话上下文和最多 4 段相关记忆。" +
                 (recipient.model.hasPrefix("ollama/") ? "" : "云端按用量计费。"))
            Button("仅允许下一条消息使用", systemImage: "text.magnifyingglass") {
                guard available, request == nil, self.status == status, model.indexTarget == recipient,
                      model.pending == nil, !model.sending else { return }
                model.nextContext = .indexed(grant)
                dismiss()
            }
            .disabled(model.pending != nil || model.sending)
            .accessibilityIdentifier("allowIndexedOnce")
        } header: {
            Text("本次使用混合检索")
        } footer: {
            Text("语义检索失败时会改用关键词。检索可能漏掉资料，回答后可核对实际提供的片段。")
        }
    }

    private func controls(_ s: MemoryIndexStatus) -> some View {
        Section {
            if s.canBuild {
                Button(s.ready ? "检查模型并按需重建" : (s.indexed == 0 ? "建立索引" : "继续更新索引")) {
                    confirmation = .build(s)
                }.accessibilityIdentifier("buildMemoryIndex")
            }
            if s.stored > 0 {
                Button("清除电脑上的索引（\(s.stored) 段）", role: .destructive) {
                    confirmation = .clear(s)
                }.accessibilityIdentifier("clearMemoryIndex")
            }
        } footer: {
            if s.canBuild {
                Text("每次最多更新 \(s.build_limit * MemoryIndexStatus.maxBatches) 段。可随时停止，已完成的批次会保留。更新不代表允许对话使用。")
            }
        }
        .disabled(request != nil)
    }

    private var confirmTitle: String {
        if case .clear? = confirmation { return "清除电脑上的记忆索引？" }
        return "允许电脑处理可分享的记忆？"
    }

    private func confirmationText(_ action: IndexAction) -> String {
        switch action {
        case .build(let s):
            return "电脑上的 \(s.vector_model ?? "") 将在本机为 \(s.eligible) 条记忆检查或更新索引，本次最多处理 \(min(s.passages, s.build_limit * MemoryIndexStatus.maxBatches)) 个片段。向量可能包含个人信息，保留在这台电脑，直到清除或相关记忆失效。"
        case .clear:
            return "只删除当前配对在电脑上保存的向量。原始记忆和聊天记录保留，以前的回答将无法再从这份索引查看来源。"
        case .refresh:
            return ""
        }
    }

    private func workingTitle(_ action: IndexAction) -> String {
        switch action {
        case .build: return "正在电脑上更新索引"
        case .clear: return "正在清除索引"
        case .refresh: return "正在读取索引状态"
        }
    }

    private func start(_ action: IndexAction) {
        guard available, request == nil else { return }
        switch action {
        case .build(let original), .clear(let original):
            guard original == status else { return }
            if case .indexed = model.nextContext { model.releaseMemoryConsent() }
        case .refresh: break
        }
        request = action
    }

    private func stop(_ message: String?) {
        request = nil
        confirmation = nil
        issue = nil
        status = nil
        notice = message
    }

    private func execute(_ action: IndexAction) async {
        guard available, let api = model.api else {
            stop("请连接电脑后再刷新。")
            return
        }
        issue = nil
        notice = nil
        do {
            try await action.perform(using: api, allowed: { available && request == action }) { status = $0 }
            if case .clear = action { notice = "索引已清除，记忆和聊天记录已保留。" }
            if case .build = action, status?.ready == false { notice = "本次更新已完成，可继续下一批。" }
        } catch {
            guard !Task.isCancelled, request == action else { return }
            status = nil
            if case .http(429, _)? = error as? ClientError {
                issue = "更新过于频繁，已保存的批次会保留。请稍后刷新。"
            } else {
                issue = error.localizedDescription
            }
        }
        if !Task.isCancelled, request == action { request = nil }
    }
}
