import XCTest

// Both runners always create a fresh simulator for this test.
// Never install this target on a phone or a simulator with a personal library.
final class LocalFlowUITests: XCTestCase {
    @MainActor
    func testDeepSeekConsentBeforeChatAndEveryPhoto() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        app.launchEnvironment["PA_PROBE_CONSENT"] = "1"
        app.launch()
        let choose = app.buttons["chooseDeepSeek"]
        XCTAssertTrue(choose.waitForExistence(timeout: 20))
        let start = app.buttons["askAboutImage"]
        XCTAssertFalse(start.exists)
        let alert = app.alerts.firstMatch
        choose.tap()
        XCTAssertTrue(alert.buttons["取消"].waitForExistence(timeout: 6))
        alert.buttons["取消"].tap()
        XCTAssertTrue(choose.waitForExistence(timeout: 6))
        XCTAssertFalse(start.exists)
        choose.tap()
        XCTAssertTrue(alert.buttons["允许并切换"].waitForExistence(timeout: 6))
        alert.buttons["允许并切换"].tap()
        XCTAssertTrue(start.waitForExistence(timeout: 8))
        start.tap()
        pickSyntheticPhoto(app)
        for _ in 0..<2 {
            app.buttons["sendImageQuestion"].tap()
            XCTAssertTrue(alert.buttons["仅发送这一次"].waitForExistence(timeout: 6))
            alert.buttons["取消"].tap()
            XCTAssertTrue(alert.waitForNonExistence(timeout: 6))
        }
        app.buttons["取消"].firstMatch.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 6))
    }

    @MainActor
    func testPhotoConfirmationAndSingleUseMemory() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        app.launch()
        exercisePhotoAndMemory(app)
    }
}

extension XCTestCase {
    // A fresh simulator has just one cancelled turn. Inspect the whole
    // query while SwiftUI replaces the streaming row. Subscripting the
    // label requires a unique match even in a transitional snapshot.
    @MainActor
    func assertSingleStoppedReply(in app: XCUIApplication, timeout: TimeInterval,
                                  file: StaticString = #filePath, line: UInt = #line) {
        let replies = app.staticTexts.matching(NSPredicate(format: "label == %@", "已停止回答"))
        let controls = app.buttons.matching(NSPredicate(format: "label == %@", "打断回答"))
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var replyCount: Int
        var controlCount: Int
        repeat {
            replyCount = replies.count
            controlCount = controls.count
            if replyCount == 1 && controlCount == 0 { return }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        } while ProcessInfo.processInfo.systemUptime < deadline
        XCTFail("Expected one stopped reply and no interrupt button. Found \(replyCount) and \(controlCount).",
                file: file, line: line)
    }

    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Synthetic " + name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    fileprivate func pickSyntheticPhoto(_ app: XCUIApplication) {
        let picker = app.buttons["chooseQuestionImage"]
        XCTAssertTrue(picker.waitForExistence(timeout: 6))
        let send = app.buttons["sendImageQuestion"]
        picker.tap()
        // The picker exposes thumbnails as images. The collection cells
        // still visible to XCTest belong to the underlying SwiftUI Form.
        let item = app.images.matching(identifier: "PXGGridLayout-Info").firstMatch
        if !item.waitForExistence(timeout: 30) {
            // Hosted simulators can leave a cold Photos service displaying
            // only its loading sheet. Reopen that sheet at most once. Never
            // tap a guessed position, dismiss permission alerts or retry send.
            let loading = app.navigationBars["PUPickerUnavailableView"]
            let cancel = loading.buttons["Cancel"]
            let spinner = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Loading")).firstMatch
            if loading.exists, spinner.exists, cancel.isHittable {
                cancel.tap()
                XCTAssertTrue(loading.waitForNonExistence(timeout: 8))
                XCTAssertTrue(picker.waitForExistence(timeout: 8))
                XCTAssertFalse(send.isEnabled)
                picker.tap()
                guard item.waitForExistence(timeout: 35) else {
                    return XCTFail("Photos remained unavailable after reopening the loading sheet")
                }
            } else if !item.exists {
                return XCTFail("Photo grid did not appear and picker was not loading")
            }
        }
        let box = item.frame
        XCTAssertTrue(app.frame.contains(box) && box.width > 60 && box.height > 60)
        // The system hosts the grid in a separate view service. XCTest
        // reports a frame for the thumbnail but no accessibility hit point.
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: box.midX - app.frame.minX, dy: box.midY - app.frame.minY)).tap()
        XCTAssertTrue(send.waitForExistence(timeout: 10))
        let enabled = NSPredicate(format: "enabled == true")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: enabled, evaluatedWith: send)], timeout: 12), .completed)
    }

    @MainActor
    func exercisePhotoAndMemory(_ app: XCUIApplication, offlineIndex: Bool = false) {
        let start = app.buttons["askAboutImage"]
        guard start.waitForExistence(timeout: 20) else {
            let failure = app.staticTexts["fixtureFailed"]
            return XCTFail(failure.exists ? failure.label : "No photo question control")
        }
        start.tap()
        let picker = app.buttons["chooseQuestionImage"]
        XCTAssertTrue(picker.waitForExistence(timeout: 6))
        let send = app.buttons["sendImageQuestion"]
        XCTAssertFalse(send.isEnabled)
        app.buttons["取消"].firstMatch.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        pickSyntheticPhoto(app)
        capture(app, "photo confirmation")
        let check = app.buttons["checkChart"]
        if !check.isHittable { app.swipeUp() }
        check.tap()
        let missing = app.staticTexts["chartDifference"]
        // The comparison lives below the original chart and its three rows.
        // Wait for actual OCR output before scrolling a compact device.
        let unreadable = app.staticTexts["交通, 未读到"]
        XCTAssertTrue(unreadable.waitForExistence(timeout: 15))
        if !missing.exists || !missing.isHittable { app.swipeUp() }
        XCTAssertTrue(missing.waitForExistence(timeout: 5))
        XCTAssertTrue(missing.isHittable)
        XCTAssertEqual(missing.label, "交通未读到金额，无法计算精确差额。")
        capture(app, "chart review")
        let choice = app.descendants(matching: .any)["chartRightCategory"].firstMatch
        if !choice.isHittable { app.swipeUp() }
        XCTAssertTrue(choice.waitForExistence(timeout: 4))
        choice.tap()
        let replacement = app.buttons["日用"].firstMatch
        XCTAssertTrue(replacement.waitForExistence(timeout: 4))
        replacement.tap()
        let compared = NSPredicate(format: "label == %@", "餐饮比日用多 12 元。")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: compared, evaluatedWith: missing)], timeout: 5), .completed)
        app.buttons["closeChart"].tap()
        XCTAssertTrue(send.waitForExistence(timeout: 4))
        if !send.isHittable { app.swipeUp() }
        send.tap()
        XCTAssertTrue(app.staticTexts["测试图，已收到。"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["看图提问 · 仅保留文字"].exists)
        capture(app, "photo answer")
        let context = app.buttons["chatContext"]
        let field = app.descendants(matching: .any)["messageInput"].firstMatch
        let allow = app.buttons["允许一次"]
        context.tap()
        let focus = app.buttons["chooseFocusedMemory"]
        XCTAssertTrue(focus.waitForExistence(timeout: 5))
        focus.tap()
        XCTAssertTrue(allow.waitForExistence(timeout: 5))
        capture(app, "one-time focused memory consent")
        allow.tap()
        XCTAssertTrue(context.waitForExistence(timeout: 5))
        XCTAssertTrue(context.label.contains("精简检索"))
        enter("我上次去杭州是哪天", in: field)
        app.buttons["sendMessage"].tap()
        let history = app.staticTexts["dayReply"]
        XCTAssertTrue(history.waitForExistence(timeout: 6))
        XCTAssertTrue(history.label.contains("没找到这个名称"))
        XCTAssertTrue(context.label.contains("普通消息"), "A map question left permission on for another turn")
        context.tap()
        let rank = app.buttons["chooseHybridMemory"]
        XCTAssertTrue(rank.waitForExistence(timeout: 5))
        rank.tap()
        XCTAssertTrue(allow.waitForExistence(timeout: 5))
        capture(app, "hybrid consent")
        allow.tap()
        XCTAssertTrue(context.waitForExistence(timeout: 5))
        XCTAssertTrue(context.label.contains("本地模型"))
        enter("今天花了多少钱", in: field)
        app.buttons["sendMessage"].tap()
        let reply = app.staticTexts["dayReply"]
        XCTAssertTrue(reply.waitForExistence(timeout: 6))
        let spending = NSPredicate(format:"label CONTAINS '还没有记录支出'")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: spending, evaluatedWith: reply)], timeout: 6), .completed)
        XCTAssertTrue(context.label.contains("普通消息"), "A local question left recall enabled for the next prompt")
        // The first ranking request gets a deliberately incomplete vector batch.
        // Require the visible fallback, fresh consent and a successful second
        // retrieval. No automatic retry or unverified success on fallback.
        context.tap()
        XCTAssertTrue(rank.waitForExistence(timeout: 5))
        rank.tap()
        XCTAssertTrue(allow.waitForExistence(timeout: 5))
        allow.tap()
        XCTAssertTrue(context.label.contains("本地模型"))
        enter("茶园", in: field)
        app.buttons["sendMessage"].tap()
        XCTAssertTrue(app.staticTexts["已核对四条关键词记录"].waitForExistence(timeout: 9))
        XCTAssertTrue(app.staticTexts["重排不可用，已按关键词检索"].waitForExistence(timeout: 5))
        XCTAssertTrue(context.label.contains("普通消息"))
        app.buttons["聊天记录"].tap()
        let fresh = app.buttons["新建聊天"]
        XCTAssertTrue(fresh.waitForExistence(timeout: 6))
        fresh.tap()
        XCTAssertTrue(app.staticTexts["有什么可以帮你？"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.staticTexts["已核对四条关键词记录"].exists)
        XCTAssertTrue(context.label.contains("普通消息"))
        context.tap()
        XCTAssertTrue(rank.waitForExistence(timeout: 5))
        rank.tap()
        XCTAssertTrue(allow.waitForExistence(timeout: 5))
        allow.tap()
        XCTAssertTrue(context.label.contains("本地模型"))
        enter("茶园", in: field)
        app.buttons["sendMessage"].tap()
        let answer = app.staticTexts["南门或西门"]
        let source = app.staticTexts["已用本地模型重排记忆"]
        XCTAssertTrue(answer.waitForExistence(timeout: 9))
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        XCTAssertTrue(context.label.contains("普通消息"))
        // Off-screen rows can still exist in the accessibility tree.
        // A reply must actually be visible above the composer after sending.
        let limit = Date().addingTimeInterval(6)
        while Date() < limit, !answer.isHittable || !source.isHittable || answer.frame.maxY > context.frame.minY {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        print("PA_CHAT_VIEW key=\(app.keyboards.count) answer=\(answer.isHittable) maxY=\(answer.frame.maxY) context=\(context.frame.minY)")
        XCTAssertTrue(answer.isHittable)
        XCTAssertTrue(source.isHittable)
        XCTAssertLessThanOrEqual(answer.frame.maxY, context.frame.minY)
        capture(app, "hybrid answer")

        exerciseMemoryIndex(app, context: context, field: field, offlineIndex: offlineIndex)
        enter("合成图片打断", in: field)
        start.tap()
        pickSyntheticPhoto(app)
        send.tap()
        XCTAssertTrue(app.staticTexts["waitingForVision"].waitForExistence(timeout: 6))
        let stop = app.buttons["打断回答"]
        XCTAssertTrue(stop.waitForExistence(timeout: 3))
        XCTAssertTrue(stop.isHittable)
        capture(app, "waiting for photo")
        stop.tap()
        assertSingleStoppedReply(in: app, timeout: 6)
        XCTAssertFalse(app.staticTexts["waitingForVision"].exists)
        XCTAssertFalse(app.staticTexts["测试图，已收到。"].exists)
    }

    @MainActor
    private func exerciseMemoryIndex(_ app: XCUIApplication, context: XCUIElement, field: XCUIElement,
                                     offlineIndex: Bool) {
        let early = offlineIndex ? "茶园最早去哪个门" : "清晨从哪里进"
        let menu = app.buttons["聊天记录"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        menu.tap()
        let new = app.buttons["新建聊天"]
        XCTAssertTrue(new.waitForExistence(timeout: 5))
        new.tap()
        XCTAssertTrue(app.staticTexts["有什么可以帮你？"].waitForExistence(timeout: 6))
        func open() {
            context.tap()
            let choose = app.buttons["chooseIndexedMemory"]
            XCTAssertTrue(choose.waitForExistence(timeout: 6))
            choose.tap()
            XCTAssertTrue(app.buttons["closeMemoryIndex"].waitForExistence(timeout: 6))
        }
        func tapRow(_ id: String) {
            let button = app.buttons[id]
            for _ in 0..<3 {
                if button.waitForExistence(timeout: 2.5) && button.isHittable && button.isEnabled { break }
                app.swipeUp()
            }
            XCTAssertTrue(button.isHittable && button.isEnabled, id)
            button.tap()
        }
        open()
        tapRow("buildMemoryIndex")
        let update = app.alerts.firstMatch.buttons["在电脑上更新"]
        XCTAssertTrue(update.waitForExistence(timeout: 6))
        capture(app, "index build consent")
        update.tap()
        tapRow("openIndexLookup")
        let query = app.descendants(matching: .any)["localIndexQuery"].firstMatch
        XCTAssertTrue(query.waitForExistence(timeout: 6))
        enter(early, in: query)
        tapRow("runIndexLookup")
        let candidate = app.staticTexts["indexCandidate0"]
        XCTAssertTrue(candidate.waitForExistence(timeout: 6))
        XCTAssertEqual(candidate.label, "茶园 最早去南门")
        XCTAssertFalse(app.buttons["pickIndexCandidate0"].exists)
        capture(app, "local candidates only")
        app.buttons["closeIndexLookup"].tap()
        XCTAssertTrue(candidate.waitForNonExistence(timeout: 5))
        tapRow("allowIndexedOnce")
        XCTAssertTrue(app.buttons["closeMemoryIndex"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(context.label.contains("索引"))
        enter(early, in: field)
        app.buttons["sendMessage"].tap()
        XCTAssertTrue(app.staticTexts["最早从南门入园"].waitForExistence(timeout: 9))
        if offlineIndex {
            XCTAssertTrue(app.staticTexts["混合检索 · 已用电脑本地模型重排"].waitForExistence(timeout: 5))
        }
        XCTAssertTrue(context.label.contains("普通消息"))
        let inspect = app.buttons["reviewMemorySources"]
        XCTAssertTrue(inspect.waitForExistence(timeout: 5))
        if !inspect.isHittable { app.swipeDown() }
        inspect.tap()
        let original = app.staticTexts["memorySourceText0"]
        XCTAssertTrue(original.waitForExistence(timeout: 5))
        XCTAssertEqual(original.label, "茶园 最早去南门")
        capture(app, "indexed answer source")
        app.buttons["closeMemorySources"].tap()
        XCTAssertTrue(original.waitForNonExistence(timeout: 5))
        menu.tap()
        XCTAssertTrue(new.waitForExistence(timeout: 5))
        new.tap()
        XCTAssertTrue(app.staticTexts["有什么可以帮你？"].waitForExistence(timeout: 6))
        enter("茶园备用从哪里进", in: field)
        open()
        tapRow("openIndexLookup")
        tapRow("runIndexLookup")
        let index = offlineIndex ? 0 : 1
        let west = app.staticTexts["indexCandidate\(index)"]
        XCTAssertTrue(west.waitForExistence(timeout: 6))
        XCTAssertEqual(west.label, "茶园 备用去西门")
        tapRow("pickIndexCandidate\(index)")
        capture(app, "choose west gate memory")
        tapRow("usePickedExcerpts")
        let consent = app.alerts.firstMatch.buttons["仅授权当前问题"]
        XCTAssertTrue(consent.waitForExistence(timeout: 5))
        capture(app, "confirm selected memory")
        consent.tap()
        XCTAssertTrue(app.buttons["closeMemoryIndex"].waitForNonExistence(timeout: 6))
        XCTAssertTrue(context.waitForExistence(timeout: 6))
        XCTAssertTrue(context.label.contains("选中的 1 段"))
        XCTAssertFalse(app.staticTexts["备用入口在西门"].exists)
        app.buttons["sendMessage"].tap()
        XCTAssertTrue(app.staticTexts["备用入口在西门"].waitForExistence(timeout: 9))
        XCTAssertTrue(context.label.contains("普通消息"))
        XCTAssertTrue(inspect.waitForExistence(timeout: 5))
        if !inspect.isHittable { app.swipeDown() }
        inspect.tap()
        XCTAssertTrue(original.waitForExistence(timeout: 6))
        XCTAssertEqual(original.label, "茶园 备用去西门")
        XCTAssertFalse(app.staticTexts["memorySourceText1"].exists)
        app.buttons["closeMemorySources"].tap()
        XCTAssertTrue(original.waitForNonExistence(timeout: 5))
        open()
        tapRow("clearMemoryIndex")
        let clear = app.alerts.firstMatch.buttons["清除索引"]
        XCTAssertTrue(clear.waitForExistence(timeout: 6))
        clear.tap()
        XCTAssertTrue(app.staticTexts["索引已清除，记忆和聊天记录已保留。"].waitForExistence(timeout: 6))
        app.buttons["closeMemoryIndex"].tap()
        XCTAssertTrue(app.buttons["closeMemoryIndex"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(context.label.contains("普通消息"))
    }
}
