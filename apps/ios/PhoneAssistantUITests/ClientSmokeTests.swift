import XCTest

final class ClientSmokeTests: XCTestCase {
    @MainActor
    func testUnpairedExpenseRoundTrip() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["今日"].waitForExistence(timeout: 10))
        app.tabBars.buttons["今日"].tap()
        let addButton = app.buttons["addExpense"]
        XCTAssertTrue(addButton.waitForExistence(timeout: 5))
        addButton.tap()
        let money = app.textFields["expenseAmount"]
        XCTAssertTrue(money.waitForExistence(timeout: 5))
        let save = app.buttons["saveExpenses"]
        XCTAssertFalse(save.isEnabled)
        money.tap()
        money.typeText("25")
        let title = app.textFields["expenseTitle"]
        title.tap()
        let name = "Lunch" + String(Int.random(in: 1000...9999))
        title.typeText(name)
        XCTAssertTrue(save.isEnabled)
        save.tap()
        let row = app.buttons.matching(identifier: "expenseRow").matching(NSPredicate(format: "label CONTAINS[c] %@", name)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 6))
        guard row.exists else { return }
        XCTAssertTrue(app.staticTexts["expenseTotal"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Local spending summary"
        shot.lifetime = .keepAlways
        add(shot)
        row.tap()
        let delete = app.buttons["删除这笔支出"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        app.buttons["确认删除"].tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
    }

    @MainActor
    func testLaunchAndPairingForm() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.textFields["messageInput"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["sendMessage"].isEnabled)
        XCTAssertTrue(app.staticTexts["先从今天开始"].exists)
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
