import SwiftUI

struct RecallNotice: View {
    @EnvironmentObject private var model: AssistantModel
    let turn: ChatTurnRecord
    @State private var review: Review?

    private struct Review: Identifiable {
        let turn: ChatTurnRecord
        let generation: Int
        var id: String { turn.id }
    }

    var body: some View {
        if let message = turn.recallDescription {
            Text(message).font(.caption).foregroundStyle(.secondary)
            if let refs = turn.indexReferences, model.supportsMemoryIndex {
                Button("核对本次提供的 \(refs.count) 段记忆", systemImage: "text.quote") {
                    review = Review(turn: turn, generation: model.connectionGeneration)
                }
                .font(.footnote)
                .buttonStyle(.borderless)
                .disabled(!model.isConnected || model.isPairing)
                .accessibilityIdentifier("reviewMemorySources")
                .sheet(item: $review) { item in
                    NavigationStack {
                        MemorySourceView(turn: item.turn, generation: item.generation)
                    }
                }
            }
        }
    }
}

private struct MemorySourceView: View {
    @EnvironmentObject private var model: AssistantModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    let turn: ChatTurnRecord
    let generation: Int
    @State private var excerpts: [String] = []
    @State private var message: String?

    private var available: Bool {
        scenePhase == .active && generation == model.connectionGeneration && model.supportsMemoryIndex &&
            model.isConnected && !model.isPairing
    }

    var body: some View {
        List {
            if !available {
                Text("连接发生变化，请返回聊天重新打开。")
            } else if let message {
                Text(message).foregroundStyle(.secondary)
            } else if excerpts.isEmpty {
                ProgressView("正在核对电脑上的原文")
            } else if let refs = turn.indexReferences {
                Section {
                    ForEach(excerpts.indices, id: \.self) { n in
                        VStack(alignment: .leading, spacing: 6) {
                            Text("来源 \(n + 1) · 记忆第 \(refs[n].version) 版 · 第 \(refs[n].part + 1) 段")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: excerpts[n]).privacySensitive()
                                .accessibilityIdentifier("memorySourceText\(n)")
                        }
                    }
                } footer: {
                    Text("这些是回答时提供给模型的原文。模型可能只用了其中一部分，也可能理解有误。关闭页面后会清除本页临时展示的原文。")
                }
            }
        }
        .navigationTitle("本次记忆来源")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }.accessibilityIdentifier("closeMemorySources")
            }
        }
        .task {
            guard available, let api = model.api else { return }
            do {
                let result = try await turn.loadIndexSources(using: api)
                if available && !Task.isCancelled { excerpts = result }
            } catch {
                guard available && !Task.isCancelled else { return }
                if case .http(409, _)? = error as? ClientError {
                    message = "记忆或索引已变化，无法核对当时的片段。不会用新内容替代原文。"
                } else {
                    message = error.localizedDescription
                }
            }
        }
        .onChange(of: available) { _, active in
            if !active {
                excerpts = []
                dismiss()
            }
        }
        .onDisappear { excerpts = [] }
    }
}
