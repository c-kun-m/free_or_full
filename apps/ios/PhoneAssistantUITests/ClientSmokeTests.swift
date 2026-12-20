import XCTest

final class ClientSmokeTests: XCTestCase {
    @MainActor
    func testLocalActivityAndSevenDayChart() {
        let app = XCUIApplication()
        app.launch()
        let tab = app.tabBars.buttons["今日"]
        XCTAssertTrue(tab.waitForExistence(timeout: 12))
        tab.tap()
        let link = app.buttons["activityDashboard"]
        guard link.waitForExistence(timeout: 5) else { return XCTFail("No activity dashboard") }
        if !link.isHittable { app.swipeUp() }
        link.tap()
        let create = app.buttons["addActivity"]
        guard create.waitForExistence(timeout: 5) else { return XCTFail("Missing activity button") }
        create.tap()
        let preset = app.buttons["preset-阅读"]
        guard preset.waitForExistence(timeout: 5) else { return XCTFail("Missing preset") }
        preset.tap()
        app.buttons["saveActivity"].tap()
        let total = app.staticTexts["activityTotal"]
        guard total.waitForExistence(timeout: 6) else { return XCTFail("Missing activity summary") }
        XCTAssertTrue(total.label.contains("分钟"))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Activity trend"
        shot.lifetime = .keepAlways
        add(shot)
        let row = app.buttons["activityRow"].firstMatch
        if !row.isHittable { app.swipeUp() }
        guard row.waitForExistence(timeout: 4) else { return XCTFail("Activity not saved") }
        row.tap()
        let remove = app.buttons["removeActivity"]
        guard remove.waitForExistence(timeout: 4) else { return XCTFail("Activity not editable") }
        remove.tap()
        app.buttons["确认删除"].tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 6))
    }

    @MainActor
    func testUnpairedExpenseRoundTrip() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["今日"].waitForExistence(timeout: 10))
        app.tabBars.buttons["今日"].tap()
        let total = app.staticTexts["expenseTotal"]
        guard total.waitForExistence(timeout: 5) else { return XCTFail("Missing expense summary") }
        let original = total.label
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
        XCTAssertTrue(save.waitForNonExistence(timeout: 6))
        let updated = NSPredicate(format: "label != %@", original)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: updated, evaluatedWith: total)], timeout: 6), .completed)
        let row = app.buttons.matching(identifier: "expenseRow").matching(NSPredicate(format: "label CONTAINS[c] %@", name)).firstMatch
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Local spending summary"
        shot.lifetime = .keepAlways
        add(shot)
        // SwiftUI List creates the detail row only after scrolling on a 4.7" display.
        for _ in 0..<3 where !row.isHittable { app.swipeUp() }
        guard row.waitForExistence(timeout: 5), row.isHittable else {
            return XCTFail("Saved expense cannot be reached from today's summary")
        }
        row.tap()
        let delete = app.buttons["删除这笔支出"]
        if !delete.isHittable { app.swipeUp() }
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        delete.tap()
        app.buttons["确认删除"].tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        if !total.isHittable { app.swipeDown() }
        let restored = NSPredicate(format: "label == %@", original)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: restored, evaluatedWith: total)], timeout: 6), .completed)
    }

    #if targetEnvironment(simulator)
    @MainActor
    func testLocalNotificationRoundTrip() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["今日"].waitForExistence(timeout: 12))
        app.tabBars.buttons["今日"].tap()
        let create = app.buttons["newAgenda"]
        XCTAssertTrue(create.waitForExistence(timeout: 6))
        create.tap()
        let input = app.textFields["agendaTitle"]
        guard input.waitForExistence(timeout: 8) else { return XCTFail("Missing agenda editor") }
        let name = "Meeting" + String(Int.random(in: 1000...9999))
        input.tap()
        input.typeText(name)
        app.buttons["saveAgenda"].tap()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = system.alerts.firstMatch
        if alert.waitForExistence(timeout: 4) {
            let message = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
            if message.localizedCaseInsensitiveContains("notification") || message.contains("通知") {
                for label in ["Allow", "允许"] where alert.buttons[label].exists {
                    alert.buttons[label].tap()
                    break
                }
            }
        }
        let predicate = NSPredicate(format: "label CONTAINS[c] %@", name)
        let row = app.buttons.matching(identifier: "agendaRow").matching(predicate).firstMatch
        guard row.waitForExistence(timeout: 12) else { return XCTFail("Reminder missing after confirmation") }
        XCTAssertTrue(row.label.contains("已安排"), row.label)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Notification delivery state"
        shot.lifetime = .keepAlways
        add(shot)
        row.tap()
        let delete = app.buttons["删除行程"]
        if !delete.isHittable { app.swipeUp() }
        XCTAssertTrue(delete.waitForExistence(timeout: 6))
        delete.tap()
        app.buttons["确认删除"].tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 6))
    }
    @MainActor
    func testAlarmKitRoundTrip() throws {
        guard #available(iOS 26.0, *) else { throw XCTSkip("AlarmKit not present") }
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["今日"].waitForExistence(timeout: 12))
        app.tabBars.buttons["今日"].tap()
        app.buttons["newAgenda"].tap()
        let channel = app.buttons["agendaChannel"]
        guard channel.waitForExistence(timeout: 6) else { return XCTFail("Missing alert channel") }
        channel.tap()
        app.buttons["系统闹钟"].tap()
        let input = app.textFields["agendaTitle"]
        let name = "Alarm" + String(Int.random(in: 1000...9999))
        input.tap()
        input.typeText(name)
        app.buttons["saveAgenda"].tap()
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = system.alerts.firstMatch
        if alert.waitForExistence(timeout: 4) {
            let message = alert.staticTexts.allElementsBoundByIndex.map(\.label).joined(separator: " ")
            if message.localizedCaseInsensitiveContains("alarm") || message.contains("闹钟") {
                for label in ["Allow", "允许"] where alert.buttons[label].exists {
                    alert.buttons[label].tap()
                    break
                }
            }
        }
        let row = app.buttons.matching(identifier: "agendaRow").matching(
            NSPredicate(format: "label CONTAINS[c] %@", name)).firstMatch
        guard row.waitForExistence(timeout: 10) else { return XCTFail("No alarm entry after confirmation") }
        let scheduled = row.label.contains("已安排")
        let state = row.label
        row.tap()
        let delete = app.buttons["删除行程"]
        if !delete.isHittable { app.swipeUp() }
        delete.tap()
        app.buttons["确认删除"].tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 6))
        XCTAssertTrue(scheduled, state)
    }
    #endif

    @MainActor
    func testStickerCreationAndInvalidation() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["今日"].waitForExistence(timeout: 12))
        app.tabBars.buttons["今日"].tap()
        let studio = app.buttons["makeSticker"]
        guard studio.waitForExistence(timeout: 5) else { return XCTFail("No sticker entry point") }
        studio.tap()
        let happy = app.buttons["mood-开心"]
        let tired = app.buttons["mood-困了"]
        XCTAssertTrue(tired.waitForExistence(timeout: 5))
        tired.tap()
        let render = app.buttons["renderSticker"]
        XCTAssertTrue(render.waitForExistence(timeout: 6))
        render.tap()
        let share = app.buttons["shareSticker"]
        XCTAssertTrue(share.waitForExistence(timeout: 6))
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Sticker studio"; shot.lifetime = .keepAlways; add(shot)
        happy.tap()
        XCTAssertTrue(share.waitForNonExistence(timeout: 4))
        XCTAssertTrue(render.exists)
        app.buttons["closeStudio"].tap()
        XCTAssertTrue(studio.waitForExistence(timeout: 6))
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
