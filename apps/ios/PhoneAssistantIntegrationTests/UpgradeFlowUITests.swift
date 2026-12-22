import XCTest

#if targetEnvironment(simulator)
/// Executed by an external runner on one new, empty simulator. The host
/// installs the previous and new archives in sequence, without uninstalling.
final class UpgradeFlowUITests: XCTestCase {
    @MainActor
    private func check(_ element: XCUIElement, contains text: String) {
        if element.exists && element.label.contains(text) { return }
        let desired = NSPredicate(format: "exists == YES AND label CONTAINS %@", text)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: desired, evaluatedWith: element)], timeout: 10),
                       .completed, "Missing expected synthetic value")
    }

    @MainActor
    private func reveal(_ element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<4 where !element.isHittable {
            if app.keyboards.firstMatch.exists {
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.74, dy: 0.40))
                let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.74, dy: 0.17))
                start.press(forDuration: 0.1, thenDragTo: end)
            } else {
                app.swipeUp()
            }
        }
        XCTAssertTrue(element.isHittable)
    }

    @MainActor
    private func checkChannel(_ app: XCUIApplication) {
        let input = app.descendants(matching: .any)["messageInput"].firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 12))
        enter("今天微信花了多少钱", in: input)
        app.buttons["sendMessage"].tap()
        let reply = app.staticTexts["dayReply"]
        check(reply, contains: "1 笔，共 40 元")
        XCTAssertFalse(reply.label.contains("未标注"))
    }

    // The 0.9 archive has a ledger and the 0.10 archive also has a map.
    // A fresh simulator is shared only across the two versions of a run.
    @MainActor
    func testSeedChannelLedger() {
        seedLedger(hasMap: false)
    }

    @MainActor
    func testSeedMapAndLedger() {
        seedLedger(hasMap: true)
        verifyMap(create: true, upgraded: false)
    }

    @MainActor
    private func seedLedger(hasMap: Bool) {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.phoneassistant.mobile")
        app.launch()
        let today = app.tabBars.buttons["今日"]
        XCTAssertTrue(today.waitForExistence(timeout: 15))
        today.tap()
        let total = app.staticTexts["expenseTotal"]
        check(total, contains: "0.00")
        check(app.buttons["channelFilter"], contains: "全部渠道")
        if !hasMap { XCTAssertFalse(app.buttons["openFootprintMap"].exists) }
        print("Ledger upgrade unpaired")
        app.buttons["addExpense"].tap()
        let amount = app.textFields["expenseAmount"]
        XCTAssertTrue(amount.waitForExistence(timeout: 8))
        // Choose the menu before raising the keyboard. On a small screen
        // an upward swipe from screen centre can start on the keyboard.
        let picker = app.descendants(matching: .any)["expenseChannel"].firstMatch
        reveal(picker, in: app)
        picker.tap()
        let channel = app.buttons["微信支付"].firstMatch
        XCTAssertTrue(channel.waitForExistence(timeout: 8))
        channel.tap()
        XCTAssertEqual(picker.value as? String, "微信支付")
        for _ in 0..<3 where !amount.isHittable { app.swipeDown() }
        XCTAssertTrue(amount.isHittable)
        amount.tap()
        amount.typeText("40")
        enter("早餐", in: app.textFields["expenseTitle"])
        let save = app.buttons["saveExpenses"]
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 10))
        check(total, contains: "40.00")
        app.tabBars.buttons["聊天"].tap()
        checkChannel(app)
        app.terminate()
        print("Ledger upgrade marked")
    }

    @MainActor
    func testReadChannelAndSaveMap() {
        verifyMap(create: true, upgraded: true)
    }

    @MainActor
    func testReadExistingMapAndLedger() {
        verifyMap(create: false, upgraded: true)
    }

    @MainActor
    private func verifyMap(create: Bool, upgraded: Bool) {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.phoneassistant.mobile")
        func openMap() {
            let today = app.tabBars.buttons["今日"]
            XCTAssertTrue(today.waitForExistence(timeout: 15))
            today.tap()
            check(app.staticTexts["expenseTotal"], contains: "40.00")
            let entry = app.buttons["openFootprintMap"]
            reveal(entry, in: app)
            entry.tap()
            XCTAssertTrue(app.buttons["selectMapPoint"].waitForExistence(timeout: 12))
        }
        app.launch()
        checkChannel(app)
        if upgraded { print("Ledger upgrade carried") }
        openMap()
        if create {
            app.buttons["selectMapPoint"].tap()
            let pin = app.buttons["saveMapCenter"]
            XCTAssertTrue(pin.waitForExistence(timeout: 8))
            pin.tap()
            let name = app.textFields["spotName"]
            XCTAssertTrue(name.waitForExistence(timeout: 8))
            enter("街角小店", in: name)
            let save = app.buttons["saveSpot"]
            XCTAssertTrue(save.isEnabled)
            save.tap()
            XCTAssertTrue(save.waitForNonExistence(timeout: 10))
            check(app.buttons["spotCount"], contains: "1 个收藏")
            print("Ledger upgrade pin")
        } else {
            check(app.buttons["spotCount"], contains: "1 个收藏")
            print("Ledger upgrade retained")
        }
        app.terminate()
        app.launch()
        checkChannel(app)
        openMap()
        let count = app.buttons["spotCount"]
        check(count, contains: "1 个收藏")
        count.tap()
        check(app.buttons.matching(identifier: "savedPlace").firstMatch, contains: "街角小店")
        app.terminate()
        print("Ledger upgrade reopened")
    }

    @MainActor
    func testSeedLegacyLedger() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.phoneassistant.mobile")
        app.launch()
        let today = app.tabBars.buttons["今日"]
        XCTAssertTrue(today.waitForExistence(timeout: 15))
        today.tap()
        let total = app.staticTexts["expenseTotal"]
        check(total, contains: "0.00")
        XCTAssertFalse(app.buttons["channelFilter"].exists)
        print("Ledger upgrade empty")
        app.buttons["addExpense"].tap()
        let amount = app.textFields["expenseAmount"]
        XCTAssertTrue(amount.waitForExistence(timeout: 8))
        amount.tap()
        amount.typeText("40")
        enter("微信消费", in: app.textFields["expenseTitle"])
        let save = app.buttons["saveExpenses"]
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8))
        check(total, contains: "40.00")
        app.terminate()
        print("Ledger upgrade seeded")
    }

    @MainActor
    func testReadAndRetagLegacyLedger() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.phoneassistant.mobile")
        app.launch()
        let today = app.tabBars.buttons["今日"]
        XCTAssertTrue(today.waitForExistence(timeout: 15))
        today.tap()
        let total = app.staticTexts["expenseTotal"]
        check(total, contains: "40.00")
        let channel = app.buttons["channelFilter"]
        check(channel, contains: "全部渠道")
        print("Ledger upgrade preserved")
        app.tabBars.buttons["聊天"].tap()
        let input = app.descendants(matching: .any)["messageInput"].firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 8))
        enter("今天微信花了多少钱", in: input)
        let submit = app.buttons["sendMessage"]
        submit.tap()
        let reply = app.staticTexts["dayReply"]
        check(reply, contains: "暂无已确认的微信支出记录")
        XCTAssertTrue(reply.label.contains("1 笔支出未标注渠道"))
        app.buttons["expandSpendingReport"].tap()
        let unmarked = app.buttons["openUnmarkedExpenses"]
        XCTAssertTrue(unmarked.waitForExistence(timeout: 8))
        unmarked.tap()
        check(channel, contains: "渠道未标注")
        check(total, contains: "40.00")
        let row = app.buttons["expenseRow"].firstMatch
        for _ in 0..<3 where !row.isHittable { app.swipeUp() }
        XCTAssertTrue(row.isHittable)
        XCTAssertTrue(row.label.contains("微信消费"))
        print("Ledger upgrade unmarked")
        row.tap()
        let picker = app.buttons["expenseChannel"]
        XCTAssertTrue(picker.waitForExistence(timeout: 8))
        if !picker.isHittable { app.swipeUp() }
        XCTAssertEqual(picker.value as? String, "未标注")
        picker.tap()
        let payment = app.buttons["微信支付"].firstMatch
        XCTAssertTrue(payment.waitForExistence(timeout: 8))
        payment.tap()
        XCTAssertEqual(picker.value as? String, "微信支付")
        let save = app.buttons["saveExpenses"]
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8))
        if !total.isHittable { app.swipeDown() }
        check(total, contains: "暂无已确认记录")
        app.buttons["clearLedgerFilter"].tap()
        check(total, contains: "40.00")
        app.tabBars.buttons["聊天"].tap()
        check(reply, contains: "1 笔，共 40 元")
        XCTAssertFalse(reply.label.contains("未标注"))
        print("Ledger upgrade retagged")
        app.terminate()
        app.launch()
        XCTAssertTrue(input.waitForExistence(timeout: 12))
        enter("今天微信花了多少钱", in: input)
        submit.tap()
        check(reply, contains: "1 笔，共 40 元")
        XCTAssertFalse(reply.label.contains("未标注"))
        today.tap()
        check(total, contains: "40.00")
        app.terminate()
        print("Ledger upgrade reopened")
    }
}
#endif
