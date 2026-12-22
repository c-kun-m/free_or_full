import SwiftUI

/// Browsing never starts a chat. A separate, explicit confirmation may
/// restrict the matching draft to a subset of the reviewed excerpts.
struct MemoryLookupView: View {
    @EnvironmentObject private var model: AssistantModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    let status: MemoryIndexStatus
    let generation: Int
    let target: IndexTarget?
    let choose: (IndexGrant) -> Void
    @State private var question: String
    @State private var request: LocalMemoryLookup?
    @State private var result: LocalMemoryLookup.Result?
    @State private var reviewedQuery: LocalMemoryLookup?
    @State private var selected: Set<Int> = []
    @State private var confirmation: IndexGrant?
    @State private var issue: String?
    @FocusState private var typing: Bool

    init(status: MemoryIndexStatus, generation: Int, initial: String, target: IndexTarget?,
         choose: @escaping (IndexGrant) -> Void) {
        self.status = status
        self.generation = generation
        self.target = target
        self.choose = choose
        _question = State(initialValue: initial)
    }

    private var available: Bool {
        phase == .active && generation == model.connectionGeneration && model.isConnected &&
            model.supportsMemoryIndex && !model.isPairing && status.valid && status.can_lookup == true
    }

    private var query: LocalMemoryLookup? { LocalMemoryLookup(question, status: status) }

    private var canChoose: Bool {
        guard available, request == nil, let target, target == model.indexTarget,
              model.supportsMemorySelection, model.pending == nil, !model.sending,
              result?.choices != nil, let reviewedQuery, reviewedQuery == query else { return false }
        return reviewedQuery.matches(model.draft)
    }

    private var grant: IndexGrant? {
        guard canChoose, let target, let result else { return nil }
        return reviewedQuery?.grant(result, indices: selected, target: target)
    }

    var body: some View {
        NavigationStack {
            List {
                if available {
                    Section {
                        TextField("想找哪件事？", text: $question, axis: .vertical)
                            .focused($typing).lineLimit(1...4).autocorrectionDisabled().privacySensitive()
                            .disabled(request != nil)
                            .accessibilityIdentifier("localIndexQuery")
                        if question.unicodeScalars.count > 384 {
                            Text("一次最多查询 384 个字符。").foregroundStyle(.orange)
                        }
                        if request == nil {
                            Button("在电脑上查找", systemImage: "magnifyingglass") {
                                guard available, let query else { return }
                                typing = false
                                resetChoices()
                                issue = nil
                                request = query
                            }
                            .disabled(query == nil)
                            .accessibilityIdentifier("runIndexLookup")
                        } else {
                            ProgressView("正在本地查找")
                            Button("停止查找", role: .cancel) { request = nil }
                        }
                    } footer: {
                        Text("点查找后，仅把这段文字交给配对电脑上的 \(status.vector_model ?? "") 做检索。不会发送到对话模型，不会写入聊天记录或整理队列。")
                    }
                    if let issue { Text(issue).foregroundStyle(.red) }
                    if let result {
                        Section {
                            Text(result.semantic ? "关键词与语义检索" : "向量模型暂不可用，已按关键词查找")
                                .foregroundStyle(.secondary)
                            if result.excerpts.isEmpty {
                                Text("没有找到候选片段，试试更具体的关键词。")
                            }
                            ForEach(result.excerpts.indices, id: \.self) { index in
                                HStack(alignment: .top) {
                                    Text(verbatim: result.excerpts[index]).privacySensitive()
                                        .accessibilityIdentifier("indexCandidate\(index)")
                                    if canChoose {
                                        Spacer()
                                        pickButton(index)
                                    }
                                }
                            }
                        } header: {
                            Text("候选原文 · 仅供核对")
                        } footer: {
                            Text("最多显示 4 段相似记忆，内容可能与问题无关。请核对人物、时间和编号。")
                        }
                        if canChoose {
                            Section {
                                Button("仅使用选中的 \(selected.count) 段…") { confirmation = grant }
                                    .disabled(grant == nil)
                                    .accessibilityIdentifier("usePickedExcerpts")
                            } footer: {
                                Text("可勾选要给回答模型的原文。确认后返回聊天，点发送才会使用。")
                            }
                        } else if target != nil, model.supportsMemorySelection, result.choices != nil {
                            Text("如需勾选原文，请先在聊天框写好问题，再用同一个问题查找。")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("本地查原文")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.accessibilityIdentifier("closeIndexLookup")
                }
            }
        }
        .alert("只授权选中的 \(selected.count) 段？", isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { allowed in
            Button("仅授权当前问题") {
                guard allowed == grant else { return }
                choose(allowed)
                dismiss()
            }
            Button("取消", role: .cancel) {}
        } message: { allowed in
            let cloud = !allowed.target.model.hasPrefix("ollama/")
            Text("发送时，\(cloud ? "云端" : "本地")模型 \(allowed.target.model) 将收到当前问题、常规会话上下文和你选中的原文。不会自动补充其他记忆。" + (cloud ? "云端按用量计费。" : ""))
        }
        .task(id: request) {
            guard let request, available, let api = model.api else { return }
            do {
                let response = try await request.run(using: api)
                guard available, self.request == request, !Task.isCancelled else { return }
                reviewedQuery = request
                result = response
            } catch {
                guard available, self.request == request, !Task.isCancelled else { return }
                issue = error.localizedDescription
            }
            self.request = nil
        }
        .onChange(of: question) { _, _ in
            resetChoices()
            issue = nil
        }
        .onChange(of: available) { _, active in
            if !active {
                clear()
                dismiss()
            }
        }
        .onDisappear { clear() }
    }

    private func pickButton(_ index: Int) -> some View {
        let checked = selected.contains(index)
        return Button {
            if checked { selected.remove(index) } else { selected.insert(index) }
        } label: {
            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                .font(.title2).frame(width: 44, height: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("\(checked ? "取消选择" : "选择")第 \(index + 1) 段")
        .accessibilityIdentifier("pickIndexCandidate\(index)")
    }

    private func resetChoices() {
        result = nil
        reviewedQuery = nil
        selected = []
        confirmation = nil
    }

    private func clear() {
        request = nil
        question = ""
        resetChoices()
        issue = nil
    }
}
