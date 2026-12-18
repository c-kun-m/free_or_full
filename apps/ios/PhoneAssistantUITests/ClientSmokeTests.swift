import XCTest

final class ClientSmokeTests: XCTestCase {
    @MainActor
    func testLaunchAndPairingForm() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.textFields["messageInput"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["sendMessage"].isEnabled)
        XCTAssertTrue(app.staticTexts["先连接你的电脑"].exists)
        XCTAssertTrue(app.buttons["startPairing"].isHittable)
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Codex'")).firstMatch.exists)
        let chat = XCTAttachment(screenshot: app.screenshot())
        chat.name = "Chat screen"; chat.lifetime = .keepAlways; add(chat)
        app.buttons["startPairing"].tap()
        XCTAssertTrue(app.textFields["pairingAddress"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["pairComputer"].isEnabled)
        let pairing = XCTAttachment(screenshot: app.screenshot())
        pairing.name = "Pairing screen"; pairing.lifetime = .keepAlways; add(pairing)
        app.buttons["关闭"].tap()
        app.tabBars.buttons["管家"].tap()
        XCTAssertTrue(app.navigationBars["管家"].waitForExistence(timeout: 5))
        app.buttons["computerTasks"].tap()
        XCTAssertTrue(app.navigationBars["电脑任务"].exists)
        app.tabBars.buttons["记忆"].tap()
        XCTAssertTrue(app.navigationBars["记忆"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["记忆保存在电脑上"].waitForExistence(timeout: 5))
        app.tabBars.buttons["设置"].tap()
        XCTAssertTrue(app.navigationBars["模型与用量"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["尚未配对电脑"].waitForExistence(timeout: 5))
    }
}
