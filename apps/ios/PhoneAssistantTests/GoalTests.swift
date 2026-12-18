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
