import XCTest

// The runner is built in a disposable project. It controls the already
// installed Release archive by bundle identifier, never a modified entry point.
#if targetEnvironment(simulator)
final class ReleaseFlowUITests: XCTestCase {
    private struct Pairing: Decodable {
        let address, fingerprint, code: String
        let features, offlineIndex: Bool
    }

    // Use the same controls and editor as the person installing the archive.
    // This path is only run with an isolated local model fixture.
    @MainActor
    private func checkFeatures(_ app: XCUIApplication, offlineIndex: Bool) {
        app.tabBars.buttons["设置"].tap()
        let menu = app.buttons["chatModel"]
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        XCTAssertTrue(menu.label.contains("请选择"))
        menu.tap()
        let model = app.buttons["ollama/pa-eye:1 · 可看图"]
        XCTAssertTrue(model.waitForExistence(timeout: 5))
        model.tap()
        XCTAssertTrue(menu.label.contains("ollama/pa-eye:1"))
        print("Release check model")

        app.tabBars.buttons["记忆"].tap()
        for item in ["最早去南门", "备用去西门", "有红茶", "可以散步", "可以停车", "午后休息"] {
            let add = app.buttons["记住一件事或安排整理"]
            XCTAssertTrue(add.waitForExistence(timeout: 6))
            add.tap()
            // SwiftUI exposes the multi-line TextField as a text field.
            // Its placeholder disappears after the first character.
            let editor = app.textFields.firstMatch
            XCTAssertTrue(editor.waitForExistence(timeout: 5))
            let note = "茶园 " + item
            enter(note, in: editor)
            let save = app.buttons["确认保存"]
            XCTAssertTrue(save.isEnabled)
            save.tap()
            XCTAssertTrue(save.waitForNonExistence(timeout: 6))
            let entry = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", note)).firstMatch
            XCTAssertTrue(entry.waitForExistence(timeout: 6))
        }
        print("Release check facts")
        app.tabBars.buttons["聊天"].tap()
        let field = app.descendants(matching: .any)["messageInput"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        enter("合成图片描述", in: field)
        exercisePhotoAndMemory(app, offlineIndex: offlineIndex)
        print("Release check exercised")
        app.terminate()
        app.launch()
        let context = app.buttons["chatContext"]
        XCTAssertTrue(context.waitForExistence(timeout: 10))
        XCTAssertTrue(context.label.contains("普通消息"))
        XCTAssertTrue(app.buttons["askAboutImage"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["已停止回答"].firstMatch.waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["打断回答"].exists)
        print("Release check reopened")
        if offlineIndex { checkNeighbors(app, context: context) }
    }

    // Only the real BGE test uses a long seventh note. The simulated embedding
    // service still checks the original six exact values and request count.
    @MainActor
    private func checkNeighbors(_ app: XCUIApplication, context: XCUIElement) {
        app.tabBars.buttons["记忆"].tap()
        let add = app.buttons["记住一件事或安排整理"]
        XCTAssertTrue(add.waitForExistence(timeout: 6))
        if !add.isHittable { app.swipeDown() }
        add.tap()
        let editor = app.textFields.firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 6))
        let question = "天文馆观星笔记"
        let note = question + "。从展台取一张星图。" + String(repeating: "参观者沿着走廊依次参观展柜。", count: 18)
            + "闭馆后在北门坐车。"
        editor.tap()
        editor.typeText(note)
        XCTAssertTrue((editor.value as? String) == note)
        let save = app.buttons["确认保存"]
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8))
        app.tabBars.buttons["聊天"].tap()
        app.buttons["聊天记录"].tap()
        let fresh = app.buttons["新建聊天"]
        XCTAssertTrue(fresh.waitForExistence(timeout: 5))
        fresh.tap()
        XCTAssertTrue(app.staticTexts["有什么可以帮你？"].waitForExistence(timeout: 6))
        enter(question, in: app.descendants(matching: .any)["messageInput"].firstMatch)
        func tap(_ id: String) {
            let control = app.buttons[id]
            for _ in 0..<3 {
                if control.waitForExistence(timeout: 2.5) && control.isEnabled && control.isHittable { break }
                app.swipeUp()
            }
            XCTAssertTrue(control.isHittable && control.isEnabled, id)
            control.tap()
        }
        context.tap()
        tap("chooseIndexedMemory")
        tap("buildMemoryIndex")
        let confirm = app.alerts.firstMatch.buttons["在电脑上更新"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 6))
        confirm.tap()
        tap("openIndexLookup")
        tap("runIndexLookup")
        let candidate = app.staticTexts["indexCandidate0"]
        XCTAssertTrue(candidate.waitForExistence(timeout: 6))
        XCTAssertTrue(candidate.label.hasPrefix(question))
        let pick = app.buttons["pickIndexCandidate0"]
        tap("pickIndexCandidate0")
        XCTAssertTrue(pick.label.hasPrefix("取消选择"))
        XCTAssertFalse(app.buttons["indexPrevious0"].isEnabled)
        tap("indexNext0")
        let last = NSPredicate(format: "label ENDSWITH %@", "闭馆后在北门坐车。")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: last, evaluatedWith: candidate)], timeout: 7), .completed)
        XCTAssertTrue(pick.waitForExistence(timeout: 5))
        XCTAssertTrue(pick.label.hasPrefix("选择"))
        XCTAssertFalse(app.buttons["indexNext0"].isEnabled)
        XCTAssertFalse(candidate.label.contains(question))
        tap("indexPrevious0")
        let first = NSPredicate(format: "label BEGINSWITH %@", question)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: first, evaluatedWith: candidate)], timeout: 7), .completed)
        XCTAssertTrue(pick.label.hasPrefix("选择"))
        app.buttons["closeIndexLookup"].tap()
        XCTAssertTrue(app.buttons["closeMemoryIndex"].waitForExistence(timeout: 6))
        app.buttons["closeMemoryIndex"].tap()
        XCTAssertTrue(context.waitForExistence(timeout: 6))
        XCTAssertTrue(context.label.contains("普通消息"))
    }

    @MainActor
    func testPackagedAppPairsRestoresAndInterrupts() throws {
        continueAfterFailure = false
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "ReleaseFixture", withExtension: "json"))
        let pairing = try JSONDecoder().decode(Pairing.self, from: Data(contentsOf: file))
        guard pairing.address.hasPrefix("https://127.0.0.1:"),
              let port = UInt16(pairing.address.dropFirst("https://127.0.0.1:".count)), port > 0,
              pairing.code.count == 32, pairing.fingerprint.count == 64,
              (pairing.code + pairing.fingerprint).allSatisfy({ $0.isHexDigit && $0.isASCII }) else {
            return XCTFail("Bad temporary fixture")
        }
        let app = XCUIApplication(bundleIdentifier: "com.phoneassistant.mobile")
        if pairing.features { app.launchArguments += ["-AppleLanguages", "(en)"] }
        app.launch()
        print("Release check launch")
        let pair = app.buttons["配对电脑"].firstMatch
        XCTAssertTrue(pair.waitForExistence(timeout: 12))
        pair.tap()
        let address = app.textFields["pairingAddress"]
        XCTAssertTrue(address.waitForExistence(timeout: 6))
        address.tap()
        address.typeText(String(pairing.address.dropFirst("https://".count)))
        XCTAssertTrue((address.value as? String) == pairing.address)
        print("Release check address")
        let fingerprint = app.descendants(matching: .any)["pairingFingerprint"].firstMatch
        XCTAssertTrue(fingerprint.waitForExistence(timeout: 6))
        fingerprint.tap()
        fingerprint.typeText(pairing.fingerprint)
        XCTAssertTrue((fingerprint.value as? String) == pairing.fingerprint)
        print("Release check fingerprint")
        let code = app.secureTextFields["oneTimePairingCode"]
        XCTAssertTrue(code.waitForExistence(timeout: 6))
        code.tap()
        code.typeText(pairing.code)
        let controls = app.buttons.matching(identifier: "pairComputer")
        XCTAssertEqual(controls.count, 1)
        let connect = controls.firstMatch
        if !connect.isHittable { app.swipeUp() }
        XCTAssertTrue(connect.isEnabled)
        connect.tap()
        print("Release check submit")
        // During dismissal SwiftUI can briefly expose both the button and
        // its progress label under the same identifier. Observe the paired
        // screen first, then require that every submit control has gone.
        let welcome = pairing.features ? "请先在「设置」里选择对话模型。" : "有什么可以帮你？"
        XCTAssertTrue(app.staticTexts[welcome].firstMatch.waitForExistence(timeout: 20))
        XCTAssertTrue(controls.firstMatch.waitForNonExistence(timeout: 12))
        XCTAssertEqual(controls.count, 0)
        XCTAssertFalse(app.buttons["askAboutImage"].exists)
        // Never accept or dismiss a save-password prompt on behalf of the
        // user. The one-time code should not create such a prompt at all.
        let prompt = app.sheets.firstMatch
        if prompt.waitForExistence(timeout: 2), !prompt.waitForNonExistence(timeout: 3) {
            XCTFail("Unexpected sheet after pairing")
        }
        print("Release check paired")
        if pairing.features {
            checkFeatures(app, offlineIndex: pairing.offlineIndex)
            return
        }
        func submit(_ message: String) {
            let input = app.descendants(matching: .any)["messageInput"].firstMatch
            let send = app.buttons["sendMessage"].firstMatch
            XCTAssertTrue(input.waitForExistence(timeout: 8))
            XCTAssertTrue(input.isEnabled && input.isHittable)
            XCTAssertTrue(send.waitForExistence(timeout: 8))
            XCTAssertFalse(send.isEnabled, "Unexpected restored draft")
            // Relaunch can delay the first keyboard transition. Use the same
            // verified per-key entry as the consent tests. Never clear existing
            // text, retry a submission or accept a different echoed prompt.
            enter(message, in: input)
            let enabled = NSPredicate(format: "enabled == true")
            XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: enabled, evaluatedWith: send)], timeout: 8),
                           .completed)
            guard input.value as? String == message else {
                return XCTFail("Synthetic input changed before submission")
            }
            send.tap()
        }
        let context = app.buttons["chatContext"]
        XCTAssertTrue(context.waitForExistence(timeout: 6))
        context.tap()
        XCTAssertTrue(app.buttons["本次使用已确认记忆"].waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["chooseHybridMemory"].exists)
        app.buttons["普通消息"].firstMatch.tap()
        submit("hold")
        let partial = app.staticTexts["模拟回复："].firstMatch
        XCTAssertTrue(partial.waitForExistence(timeout: 10))
        print("Release check partial")
        app.terminate()
        app.launch()
        XCTAssertTrue(partial.waitForExistence(timeout: 12))
        let interrupt = app.buttons["打断回答"]
        XCTAssertTrue(interrupt.waitForExistence(timeout: 6))
        print("Release check restored")
        interrupt.tap()
        let stopped = app.staticTexts["已停止回答"].firstMatch
        XCTAssertTrue(stopped.waitForExistence(timeout: 10))
        print("Release check cancelled")
        app.terminate()
        app.launch()
        XCTAssertTrue(stopped.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["已连接"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(interrupt.exists)
        print("Release check terminal")
        submit("hello")
        let reply = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "模拟回复：hello")).firstMatch
        XCTAssertTrue(reply.waitForExistence(timeout: 10))
        print("Release check answered")
    }
}
#endif
