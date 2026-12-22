import SwiftUI

struct ResearchPrompt: Identifiable, Equatable {
    let id = UUID()
    let method: String
    let question: String
    let original: String
    static func parse(_ original: String) -> Self? {
        let text = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            ("codex", #"^(?:请|帮我|请帮我)?\s*(?:问一下|问问|问|让|调用|交给|使用|用)\s*(?:电脑上?的?)?\s*(?:codex|code\s*x|扣得克斯)(?![a-z0-9_])\s*(?:研究一下|研究|分析一下|分析|看看|回答一下|回答)?\s*"#),
            ("codex", #"^codex\s*[:：，,]\s*"#),
            ("web", #"^(?:请|帮我|请帮我)?\s*(?:联网搜一下|联网搜索|联网查一下|联网查找|联网查|联网搜|上网搜一下|上网搜索)\s*"#),
            (StewardGoal.hybridLibrary, #"^(?:请|帮我|请帮我)?\s*混合(?:检索|查询|查|搜)(?:本地|电脑)?资料库\s*"#),
            ("library", #"^(?:请|帮我|请帮我)?\s*(?:查电脑资料库|搜本地资料库|查本地资料库|查资料库|搜资料库)\s*"#)
        ]
        for (method, pattern) in patterns {
            if let match = text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) {
                let separators = CharacterSet(charactersIn: "，,：: ").union(.whitespacesAndNewlines)
                let remaining = text[match.upperBound...].trimmingCharacters(in: separators)
                return .init(method: method, question: remaining, original: original)
            }
        }
        return nil
    }
    func plan(question: String) -> GoalInput {
        var plan = GoalInput()
        plan.request_id = id.uuidString
        plan.title = question.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        plan.questions = [plan.title]
        plan.method = method
        plan.days = 1
        return plan
    }
}

extension GoalInput {
    // Never turn an old retry, a rewritten plan or a proposed goal into
    // implicit permission to run a new question.
    func permitsImmediateRun(_ goal: StewardGoal) -> Bool {
        valid && goal.version == 1 && !goal.automatic && goal.attempts == 0 && goal.completed == 0 &&
        goal.state == "ready" && goal.method == method && goal.title == title && questions.count == 1 &&
        goal.steps.map(\.question) == questions && !goal.expired && (goal.criterion ?? "") == criterion &&
        (goal.origin ?? "").isEmpty && goal.steps.first?.state == "queued" && goal.steps.first?.attempts == 0 &&
        goal.steps.first?.number == 1 && goal.steps.first?.result == nil
    }
}

struct QuickResearch: View {
    let prompt: ResearchPrompt
    let service: GoalService
    @ObservedObject var voice: VoiceController
    @EnvironmentObject private var model: AssistantModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @AppStorage("pa.readReplies") private var readReplies = false
    @State private var question: String
    @State private var policy: AnalysisPolicy?
    @State private var saved: StewardGoal?
    @State private var issue: String?
    @State private var uncertain: GoalInput?
    @State private var sending = false
    @State private var confirm = false
    @State private var authorizedRead = false

    init(_ prompt: ResearchPrompt, api: any CompanionTransport, voice: VoiceController) {
        self.prompt = prompt
        self.service = GoalService(api: api)
        self.voice = voice
        _question = State(initialValue: prompt.question)
    }
    private var plan: GoalInput { uncertain ?? prompt.plan(question: question) }
    private var label: String { StewardGoal.methods[prompt.method] ?? "研究" }
    private var supported: Bool { prompt.method != StewardGoal.hybridLibrary || model.supportsLibraryIndex }

    var body: some View {
        NavigationStack {
            Group {
                if let saved {
                    GoalDetail(service: service, initial: saved, voice: voice, quick: true,
                               automaticRead: authorizedRead && readReplies, initialIssue: issue)
                } else {
                    review
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(saved == nil ? "取消" : "关闭") { dismiss() }.disabled(sending)
                }
            }
        }
        .task { await refresh() }
        .interactiveDismissDisabled(sending)
        .alert("确认交给\(label)？", isPresented: $confirm) {
            Button("确认一次") {
                guard let policy else { return }
                let request = plan
                Task { await submit(request, permission: policy) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("只运行这一条问题，结果保存到「管家」。\n\n" + plan.title)
        }
    }

    private var review: some View {
        Form {
            Section("只发送这一条问题") {
                TextField("输入要研究的问题", text: $question, axis: .vertical)
                    .lineLimit(2...8).disabled(uncertain != nil)
                    .accessibilityIdentifier("researchQuestion")
                Text("\(plan.title.unicodeScalars.count) / 240").font(.caption).foregroundStyle(.secondary)
            }
            Section {
                if let policy {
                    if !supported {
                        Text("电脑未启用资料库混合检索。").foregroundStyle(.orange)
                    } else if let problem = policy.researchProblem(forMethod: prompt.method) {
                        Text(problem).foregroundStyle(.orange)
                    } else {
                        switch prompt.method {
                        case "codex":
                            LabeledContent("电脑 Codex", value: policy.codex_model ?? "")
                            Text("使用一次研究额度和一个 Codex 回合，可能消耗套餐或产生费用。电脑仅在临时空目录内分析问题，无法读取或修改你的项目。")
                        case "web":
                            LabeledContent("搜索服务", value: policy.web_provider ?? "")
                            Text("使用一次研究额度和一次联网额度。搜索服务可能转发查询，请勿填写私密内容。")
                        case StewardGoal.hybridLibrary:
                            LabeledContent("本地分析", value: policy.researchModel)
                            Text("使用一次研究额度。" + StewardGoal.hybridNotice)
                        default:
                            LabeledContent("本地分析", value: policy.researchModel)
                            Text("仅检索电脑上已指定的本地资料库，使用一次研究额度和一次资料库额度。")
                        }
                    }
                } else if issue == nil { ProgressView("正在核对工具与额度…") }
                if let issue {
                    Text(issue).foregroundStyle(.red)
                    Button("重新读取授权") { Task { await refresh() } }
                }
                Button(uncertain == nil ? "核对并运行一次" : "核对上次请求") { confirm = true }
                    .disabled(!supported || !plan.valid || policy == nil || policy?.researchProblem(forMethod: prompt.method) != nil || !model.isConnected)
                    .accessibilityIdentifier("approveResearch")
            } footer: {
                Text("不会自动发送聊天记录、个人记忆或账本。确认后先创建一个有效期 1 天的目标，未授权定时运行。")
            }
        }
        .disabled(sending)
        .navigationTitle(label).navigationBarTitleDisplayMode(.inline)
    }

    private func refresh() async {
        do { policy = try await service.policy(); issue = nil }
        catch { if !Task.isCancelled { issue = error.localizedDescription } }
    }
    private func submit(_ request: GoalInput, permission: AnalysisPolicy) async {
        guard !sending, saved == nil, request.valid, phase == .active, supported, model.isConnected,
              permission.researchProblem(forMethod: request.method) == nil else { return }
        let generation = model.connectionGeneration
        sending = true
        defer { sending = false }
        uncertain = request
        do {
            let result = try await service.save(request, editing: nil)
            guard model.connectionGeneration == generation else { return }
            if model.draft == prompt.original { model.draft = "" }
            issue = nil
            if request.permitsImmediateRun(result), phase == .active, supported, model.isConnected, !Task.isCancelled {
                do {
                    let running = try await service.perform("run", goal: result, policy: permission)
                    guard model.connectionGeneration == generation else { return }
                    authorizedRead = phase == .active
                    saved = running
                } catch {
                    issue = "执行回执未确认，请核对目标状态和用量。" + error.localizedDescription
                    saved = (try? await service.detail(result.id)) ?? result
                }
            } else {
                saved = result
                issue = "已保留目标，请查看当前状态。本次没有重新派发。"
            }
        } catch {
            if case ClientError.http(let status, _) = error, (400...499).contains(status) && status != 409 {
                uncertain = nil
            }
            issue = error.localizedDescription
        }
    }
}
