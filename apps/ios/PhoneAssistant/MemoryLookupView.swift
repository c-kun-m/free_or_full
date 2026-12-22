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
    @State private var page: LocalMemoryLookup.Page?
    @State private var result: LocalMemoryLookup.Result?
    @State private var reviewedQuery: LocalMemoryLookup?
    @State private var selected: Set<String> = []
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
        guard available, request == nil, page == nil, let target, target == model.indexTarget,
              model.supportsMemorySelection, model.pending == nil, !model.sending,
              result?.choices != nil, let reviewedQuery, reviewedQuery == query else { return false }
        return reviewedQuery.matches(model.draft)
    }

    private var grant: IndexGrant? {
        guard canChoose, let target, let result else { return nil }
        return reviewedQuery?.grant(result, choosing: selected, target: target)
    }

    var body: some View {
        NavigationStack {
            List {
                if available {
                    Section {
                        TextField("想找哪件事？", text: $question, axis: .vertical)
                            .focused($typing).lineLimit(1...4).autocorrectionDisabled().privacySensitive()
                            .disabled(request != nil || page != nil)
                            .accessibilityIdentifier("localIndexQuery")
                        if question.unicodeScalars.count > 384 {
                            Text("一次最多查询 384 个字符。").foregroundStyle(.orange)
                        }
                        if page != nil {
                            Button("停止翻页", role: .cancel) { page = nil }
                        } else if request == nil {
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
                                VStack(alignment: .leading, spacing: 6) {
                                    if let position = result.positions?[index], position.count > 1 {
                                        navigator(index, position, result)
                                    }
                                    HStack(alignment: .top) {
                                        Text(verbatim: result.excerpts[index]).privacySensitive()
                                            .accessibilityIdentifier("indexCandidate\(index)")
                                        if canChoose, let key = result.choices?[index] {
                                            Spacer()
                                            pickButton(index, key)
                                        }
                                    }
                                }
                            }
                        } header: {
                            Text("候选原文 · 仅供核对")
                        } footer: {
                            Text("最多显示 4 段相似记忆，内容可能与问题无关。请核对人物、时间和编号。")
                            if result.positions != nil {
                                Text("翻页只查看同一条记忆的相邻原文。相邻段落有少量重叠，翻页后需重新勾选这一条。")
                            }
                        }
                        if canChoose {
                            Section {
                                Button("仅使用选中的 \(selected.count) 段…") { confirmation = grant }
                                    .disabled(grant == nil)
                                    .accessibilityIdentifier("usePickedExcerpts")
                            } footer: {
                                Text("可勾选要给回答模型的原文。确认后返回聊天，点发送才会使用。")
                            }
                        } else if page == nil, target != nil, model.supportsMemorySelection, result.choices != nil {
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
        .task(id: page) {
            guard let page, available, let api = model.api, let result else { return }
            do {
                let updated = try await page.run(in: result, using: api)
                guard available, self.page == page, reviewedQuery == page.lookup, !Task.isCancelled else { return }
                self.result = updated
                self.page = nil
            } catch {
                guard available, self.page == page, !Task.isCancelled else { return }
                resetChoices()
                issue = error.localizedDescription
            }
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

    private func navigator(_ index: Int, _ position: LocalMemoryLookup.Position,
                           _ result: LocalMemoryLookup.Result) -> some View {
        HStack(spacing: 4) {
            pageButton(index, result, -1)
            Spacer()
            if page?.index == index {
                ProgressView().accessibilityLabel("正在读取相邻原文")
            } else {
                Text("第 \(position.part + 1) 段，共 \(position.count) 段")
                    .font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityIdentifier("indexPosition\(index)")
            }
            Spacer()
            pageButton(index, result, 1)
        }
    }

    private func pageButton(_ index: Int, _ result: LocalMemoryLookup.Result, _ step: Int) -> some View {
        let turn = reviewedQuery.flatMap { LocalMemoryLookup.Page($0, in: result, index: index, step: step) }
        return Button {
            guard available, let turn, page == nil, query == turn.lookup, confirmation == nil else { return }
            // A checked row must never silently authorize its replacement.
            selected.remove(turn.from)
            issue = nil
            page = turn
        } label: {
            Image(systemName: step < 0 ? "chevron.left" : "chevron.right")
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .disabled(page != nil || turn == nil)
        .accessibilityLabel(step < 0 ? "查看上一段" : "查看下一段")
        .accessibilityIdentifier((step < 0 ? "indexPrevious" : "indexNext") + String(index))
    }

    private func pickButton(_ index: Int, _ key: String) -> some View {
        let checked = selected.contains(key)
        return Button {
            guard canChoose, let choices = result?.choices, choices.indices.contains(index),
                  choices[index] == key else { return }
            if checked { selected.remove(key) } else { selected.insert(key) }
        } label: {
            Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                .font(.title2).frame(width: 44, height: 44)
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("\(checked ? "取消选择" : "选择")第 \(index + 1) 段")
        .accessibilityIdentifier("pickIndexCandidate\(index)")
    }

    private func resetChoices() {
        page = nil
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
