import XCTest

// check-ios-local-ui.py always creates a fresh simulator for this test.
// Never install this target on a phone or a simulator with a personal library.
final class LocalFlowUITests: XCTestCase {
    @MainActor
    private func capture(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Synthetic " + name
        shot.lifetime = .keepAlways
        add(shot)
    }

    @MainActor
    func testPhotoConfirmationAndSingleUseMemory() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-AppleLanguages", "(en)"]
        app.launch()
        let start = app.buttons["askAboutImage"]
        XCTAssertTrue(start.waitForExistence(timeout: 20))
        start.tap()
        let picker = app.buttons["chooseQuestionImage"]
        XCTAssertTrue(picker.waitForExistence(timeout: 6))
        let send = app.buttons["sendImageQuestion"]
        XCTAssertFalse(send.isEnabled)
        app.buttons["取消"].firstMatch.tap()
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        start.tap()
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        picker.tap()
        // The picker exposes thumbnails as images. The collection cells
        // still visible to XCTest belong to the underlying SwiftUI Form.
        let item = app.images.matching(identifier: "PXGGridLayout-Info").firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 12))
        let box = item.frame
        XCTAssertTrue(app.frame.contains(box) && box.width > 60 && box.height > 60)
        // The system hosts the grid in a separate view service. XCTest
        // reports a frame for the thumbnail but no accessibility hit point.
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: box.midX - app.frame.minX, dy: box.midY - app.frame.minY)).tap()
        XCTAssertTrue(send.waitForExistence(timeout: 10))
        let enabled = NSPredicate(format: "enabled == true")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: enabled, evaluatedWith: send)], timeout: 12), .completed)
        capture(app, "photo confirmation")
        if !send.isHittable { app.swipeUp() }
        send.tap()
        XCTAssertTrue(app.staticTexts["测试图，已收到。"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["看图提问 · 仅保留文字"].exists)
        capture(app, "photo answer")
        let context = app.buttons["chatContext"]
        context.tap()
        let rank = app.buttons["chooseHybridMemory"]
        XCTAssertTrue(rank.waitForExistence(timeout: 5))
        rank.tap()
        let allow = app.buttons["允许一次"]
        XCTAssertTrue(allow.waitForExistence(timeout: 5))
        capture(app, "hybrid consent")
        allow.tap()
        XCTAssertTrue(context.waitForExistence(timeout: 5))
        XCTAssertTrue(context.label.contains("本地模型"))
        let field = app.descendants(matching: .any)["messageInput"].firstMatch
        field.tap()
        field.typeText("茶园")
        app.buttons["sendMessage"].tap()
        XCTAssertTrue(app.staticTexts["南门或西门"].waitForExistence(timeout: 9))
        XCTAssertTrue(app.staticTexts["已用本地模型重排记忆"].exists)
        XCTAssertTrue(context.label.contains("普通消息"))
        capture(app, "hybrid answer")
    }
}
