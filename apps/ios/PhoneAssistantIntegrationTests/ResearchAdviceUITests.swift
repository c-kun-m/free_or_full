import XCTest

#if targetEnvironment(simulator)
@MainActor
final class ResearchAdviceUITests: XCTestCase {
    func testOnlyPostConsentResultIsOfferedAndOpeningNeverRunsResearchAgain() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let today = app.tabBars.buttons["今日"]
        XCTAssertTrue(today.waitForExistence(timeout: 18))
        XCTAssertFalse(app.buttons["openAdvice"].exists)
        today.tap()
        let open = app.buttons["openFootprintMap"]
        for _ in 0..<3 where !open.isHittable { app.swipeUp() }
        XCTAssertTrue(open.waitForExistence(timeout: 6))
        open.tap()
        let settings = app.buttons["footprintSettings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 8))
        settings.tap()
        let research = app.switches["enableGoalAdvice"].firstMatch
        for _ in 0..<3 where !research.isHittable { app.swipeUp() }
        XCTAssertTrue(research.isEnabled)
        XCTAssertEqual(research.value as? String, "0")
        let toggle = research.switches.firstMatch
        if toggle.exists { toggle.tap() } else { research.tap() }
        XCTAssertEqual(research.value as? String, "1")
        let hours = app.buttons["toggleAdviceHours"]
        for _ in 0..<3 where !hours.isHittable { app.swipeUp() }
        XCTAssertTrue(hours.waitForExistence(timeout: 6))
        hours.tap()
        app.buttons["完成"].firstMatch.tap()
        let prepared = app.buttons["fixtureReady"]
        XCTAssertTrue(prepared.waitForExistence(timeout: 12))
        #if !RESULT_WHILE_OPEN
        prepared.tap()
        #endif
        app.navigationBars["足迹地图"].buttons.firstMatch.tap()
        let chat = app.tabBars.buttons["聊天"]
        XCTAssertTrue(chat.waitForExistence(timeout: 6))
        chat.tap()
        let action = app.buttons["openAdvice"]
        #if RESULT_WHILE_OPEN
        XCTAssertFalse(action.waitForExistence(timeout: 4))
        XCTAssertTrue(prepared.waitForExistence(timeout: 6))
        prepared.tap()
        #if RESULT_AFTER_AGENDA
        XCTAssertFalse(action.waitForExistence(timeout: 4))
        XCTAssertTrue(action.waitForExistence(timeout: 125))
        print("RESEARCH_UI remained idle through the scheduled quiet window")
        #else
        XCTAssertTrue(action.waitForExistence(timeout: 42))
        #endif
        XCTAssertFalse(app.staticTexts["fixtureFailed"].exists)
        print("RESEARCH_UI received an opt-in event and refreshed while remaining on chat")
        #else
        XCTAssertTrue(action.waitForExistence(timeout: 8))
        #endif
        let title = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '周末郊游带什么'")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '历史任务整理说明'")).firstMatch.exists)
        #if WITHDRAW_RESULT
        let remove = app.buttons["fixtureWithdraw"]
        XCTAssertTrue(remove.waitForExistence(timeout: 5))
        remove.tap()
        XCTAssertTrue(remove.waitForNonExistence(timeout: 6))
        action.tap()
        let message = app.alerts.staticTexts.matching(NSPredicate(format: "label CONTAINS '没有重新执行任务'")).firstMatch
        XCTAssertTrue(message.waitForExistence(timeout: 8))
        XCTAssertFalse(app.navigationBars["目标详情"].exists)
        app.alerts.buttons["知道了"].tap()
        print("RESEARCH_UI withdrawn result stopped at detail recheck")
        #else
        let card = XCTAttachment(screenshot: app.screenshot())
        card.name = "New completed research offered"
        card.lifetime = .keepAlways
        add(card)
        action.tap()
        XCTAssertTrue(app.navigationBars["目标详情"].waitForExistence(timeout: 8))
        let read = app.buttons["朗读结果"].firstMatch
        for _ in 0..<4 where !read.isHittable { app.swipeUp() }
        XCTAssertTrue(read.waitForExistence(timeout: 6))
        let detail = XCTAttachment(screenshot: app.screenshot())
        detail.name = "Completed research reopened"
        detail.lifetime = .keepAlways
        add(detail)
        app.buttons["完成"].firstMatch.tap()
        XCTAssertTrue(read.waitForNonExistence(timeout: 6))
        print("RESEARCH_UI opened the correct existing result")
        #endif
        XCTAssertTrue(action.waitForNonExistence(timeout: 6))
        today.tap()
        chat.tap()
        XCTAssertFalse(action.waitForExistence(timeout: 3))
        app.terminate()
    }
}
#endif
