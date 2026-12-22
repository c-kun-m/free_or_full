import SwiftUI

/// Review suggestions on this phone without creating a chat, reranking
/// passages with a second model, or granting permission to answer.
struct MemoryLookupView: View {
    @EnvironmentObject private var model: AssistantModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    let status: MemoryIndexStatus
    let generation: Int
    @State private var question: String
    @State private var request: LocalMemoryLookup?
    @State private var result: LocalMemoryLookup.Result?
    @State private var issue: String?
    @FocusState private var typing: Bool

    init(status: MemoryIndexStatus, generation: Int, initial: String) {
        self.status = status
        self.generation = generation
        _question = State(initialValue: initial)
    }

    private var available: Bool {
        phase == .active && generation == model.connectionGeneration && model.isConnected &&
            model.supportsMemoryIndex && !model.isPairing && status.valid && status.can_lookup == true
    }

    private var query: LocalMemoryLookup? { LocalMemoryLookup(question, status: status) }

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
                                result = nil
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
                                Text(verbatim: result.excerpts[index]).privacySensitive()
                                    .accessibilityIdentifier("indexCandidate\(index)")
                            }
                        } header: {
                            Text("候选原文 · 仅供核对")
                        } footer: {
                            Text("最多显示 4 段相似记忆，内容可能与问题无关。请核对人物、时间和编号。")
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
        .task(id: request) {
            guard let request, available, let api = model.api else { return }
            do {
                let response = try await request.run(using: api)
                guard available, self.request == request, !Task.isCancelled else { return }
                result = response
            } catch {
                guard available, self.request == request, !Task.isCancelled else { return }
                issue = error.localizedDescription
            }
            self.request = nil
        }
        .onChange(of: question) { _, _ in
            result = nil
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

    private func clear() {
        request = nil
        question = ""
        result = nil
        issue = nil
    }
}
