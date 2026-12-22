import XCTest
@testable import PhoneAssistant

final class GoalTests: XCTestCase {
    func testGoalInputValidatesPlanBeforeNetworkRequest() {
        var plan = GoalInput()
        XCTAssertFalse(plan.valid)
        plan.title = "列出本周整理照片的步骤"
        XCTAssertTrue(plan.valid)
        plan.questions = ["   清理   缓存 ", "清理 缓存"]
        XCTAssertFalse(plan.valid)
        plan.questions = ["A", "a"]
        XCTAssertFalse(plan.valid)
        plan.questions = ["找出重复照片", "备份"]
        XCTAssertTrue(plan.valid)
        plan.days = 31
        XCTAssertFalse(plan.valid)
        plan.days = 2
        plan.priority = -1
        XCTAssertFalse(plan.valid)
        plan.priority = 1
        plan.method = "unsupported"
        XCTAssertFalse(plan.valid)
        plan.method = "checklist"
        plan.questions = (1...6).map { String($0) }
        XCTAssertFalse(plan.valid)
    }

    func testQuickResearchIsExplicitAndScopedToOneQuestion() throws {
        for (raw, method) in [("问一下 Codex，怎么分组", "codex"), ("请让电脑上的 Code X 研究一下 怎么分组", "codex"),
                              ("CODEX: 怎么分组", "codex"), ("帮我联网搜索：怎么分组", "web"),
                              ("查本地资料库 怎么分组", "library"), ("混合查资料库，怎么分组", "library_hybrid"),
                              ("请帮我混合检索电脑资料库 怎么分组", "library_hybrid")] {
            let instruction = try XCTUnwrap(ResearchPrompt.parse(raw))
            XCTAssertEqual(instruction.question, "怎么分组")
            XCTAssertEqual(instruction.method, method)
            XCTAssertEqual(instruction.original, raw)
            let plan = instruction.plan(question: "  实际 \n   问题  ")
            XCTAssertEqual(plan.request_id, instruction.id.uuidString)
            XCTAssertEqual(plan.questions, ["实际 问题"])
            XCTAssertEqual(plan.days, 1)
            XCTAssertTrue(plan.valid)
        }
        for text in ["你了解 Codex 吗", "如何联网搜索", "用CodexFoo", "我昨天查资料库", "Codex 是什么"] {
            XCTAssertNil(ResearchPrompt.parse(text))
        }
        let empty = try XCTUnwrap(ResearchPrompt.parse("问 Codex"))
        XCTAssertFalse(empty.plan(question: empty.question).valid)
        XCTAssertFalse(empty.plan(question: String(repeating: "问", count: 241)).valid)
    }

    func testHybridResearchUsesExistingLimitsAndOnlyLocalGeneration() {
        var p = AnalysisPolicy(version: 1, enabled: true, paused: false, daily: 2, weekly: 10, per_run: 1,
                               daily_seconds: 60, run_seconds: 20,
                               routes: ["research": .init(limit: 1, model: "builtin/extractive")],
                               model_limits: ["builtin/extractive": 1])
        for method in ["library", "library_hybrid"] {
            p.library_daily = 0
            XCTAssertNotNil(p.researchProblem(forMethod: method))
            p.library_daily = 1
            for name in ["ollama/test", "builtin/extractive", "deepseek/deepseek-flash", "openai/test", "unknown"] {
                p.routes["research"]?.model = name
                p.model_limits[name] = 1
                XCTAssertEqual(p.researchProblem(forMethod: method) == nil, name.hasPrefix("ollama/") || name == "builtin/extractive")
            }
        }
    }

    func testQuickResearchRejectsReplayedModifiedOrStartedSteps() throws {
        let request = try XCTUnwrap(ResearchPrompt.parse("问 Codex 问题")).plan(question: "问题")
        let literal = #"{"id":"G","title":"问题","method":"codex","state":"ready","version":1,"priority":1,"completed":0,"attempts":0,"steps":[{"number":1,"question":"问题","state":"queued","attempts":0}],"automatic":false,"expires_ms":4102444800000,"updated_ms":1}"#
        func permitted(_ raw: String) throws -> Bool {
            request.permitsImmediateRun(try JSONDecoder().decode(StewardGoal.self, from: Data(raw.utf8)))
        }
        XCTAssertTrue(try permitted(literal))
        for (a,b) in [("ready","proposed"),("queued","running"),("codex","web"),("false","true"),
                      (#""version":1"#,#""version":2"#), (#""question":"问题""#,#""question":"其他""#),
                      (#""queued","attempts":0"#,#""queued","attempts":1"#),
                      (#""id":"G""#, #""id":"G","origin":"dream""#), ("4102444800000","1")] {
            XCTAssertFalse(try permitted(literal.replacingOccurrences(of: a, with: b)))
        }
    }

    func testEditingHasNewIdAndKeepsSteps() throws {
        let bytes = Data(#"{"id":"G","title":"准备","method":"checklist","state":"paused","version":2,"priority":2,"completed":1,"attempts":0,"steps":[{"number":1,"question":"整理","state":"done","attempts":0}],"automatic":false,"expires_ms":1,"updated_ms":1}"#.utf8)
        let old = try JSONDecoder().decode(StewardGoal.self, from: bytes)
        XCTAssertTrue(old.expired)
        XCTAssertEqual(old.status, "已到期")
        let plan = GoalInput(goal: old)
        XCTAssertTrue(plan.valid)
        XCTAssertEqual(plan.days, 1)
        XCTAssertEqual(plan.questions, ["整理"])
        XCTAssertNotEqual(plan.request_id, GoalInput(goal: old).request_id)
    }
}
