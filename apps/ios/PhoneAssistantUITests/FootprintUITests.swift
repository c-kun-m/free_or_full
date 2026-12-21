import XCTest

#if targetEnvironment(simulator)
@MainActor
final class FootprintUITests: XCTestCase {
    private func capture(_ name: String, _ app: XCUIApplication) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.lifetime = .keepAlways
        shot.name = name
        add(shot)
    }

    private func open(_ app: XCUIApplication) throws {
        app.launch()
        let today = app.tabBars.buttons["今日"]
        guard today.waitForExistence(timeout: 15) else { return XCTFail("No Today tab") }
        today.tap()
        let link = app.buttons["openFootprintMap"]
        for _ in 0..<3 where !link.isHittable { app.swipeUp() }
        guard link.waitForExistence(timeout: 6), link.isHittable else { return XCTFail("No footprints entry") }
        link.tap()
        XCTAssertTrue(app.buttons["selectMapPoint"].waitForExistence(timeout: 8))
    }

    func testSaveMapPointRelaunchAddVisitAndDelete() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        try open(app)
        capture("Map", app)
        app.buttons["selectMapPoint"].tap()
        let mark = app.buttons["saveMapCenter"]
        XCTAssertTrue(mark.waitForExistence(timeout: 5))
        XCTAssertTrue(mark.isEnabled)
        mark.tap()
        let name = app.textFields["spotName"]
        XCTAssertTrue(name.waitForExistence(timeout: 6))
        let tag = "Cafe" + String(Int.random(in: 10000...99999))
        name.tap()
        name.typeText(tag)
        let cancel = app.buttons["cancelTripEdit"]
        cancel.tap()
        let keep = app.alerts.buttons["继续编辑"]
        XCTAssertTrue(keep.waitForExistence(timeout: 4))
        keep.tap()
        XCTAssertTrue(keep.waitForNonExistence(timeout: 4))
        XCTAssertEqual(name.value as? String, tag)
        let field = app.textFields["trailCityName"]
        XCTAssertTrue(field.waitForExistence(timeout: 6))
        if field.isHittable && field.value as? String == field.placeholderValue {
            field.tap()
            field.typeText("Sample")
        }
        let save = app.buttons["saveSpot"]
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.buttons["spotCount"].waitForExistence(timeout: 6))
        capture("Map with bookmark", app)
        app.terminate()
        try open(app)
        app.buttons["spotCount"].tap()
        let row = app.buttons.matching(identifier: "savedPlace")
            .matching(NSPredicate(format:"label CONTAINS %@", tag)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        XCTAssertTrue(row.label.contains("想去"))
        row.tap()
        XCTAssertTrue(app.buttons["anotherVisit"].waitForExistence(timeout: 5))
        app.buttons["anotherVisit"].tap()
        let add = app.buttons["saveNote"]
        XCTAssertTrue(add.waitForExistence(timeout: 6))
        XCTAssertTrue(add.isEnabled)
        add.tap()
        XCTAssertTrue(add.waitForNonExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["去过 1 次"].waitForExistence(timeout: 7))
        app.buttons["anotherVisit"].tap()
        XCTAssertTrue(add.waitForExistence(timeout: 6))
        let note = app.textFields["travelNote"]
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        note.tap()
        note.typeText("discarded")
        cancel.tap()
        let discard = app.alerts.buttons["放弃修改"]
        XCTAssertTrue(discard.waitForExistence(timeout: 4))
        discard.tap()
        XCTAssertTrue(add.waitForNonExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["去过 1 次"].waitForExistence(timeout: 7))
        XCTAssertFalse(app.staticTexts["discarded"].exists)
        capture("Visit history", app)
        let delete = app.buttons["deleteSpot"]
        for _ in 0..<3 where !delete.isHittable { app.swipeUp() }
        XCTAssertTrue(delete.waitForExistence(timeout: 4))
        delete.tap()
        app.buttons["删除地点和附件"].tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 8))
    }

    func testLocalMapFromChatAndOptInSettings() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let input = app.descendants(matching: .any).matching(identifier:"messageInput").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 12))
        enter("打开足迹地图", in: input)
        app.buttons["sendMessage"].tap()
        let settings = app.buttons["footprintSettings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
        settings.tap()
        let bg = app.switches["backgroundVisits"].firstMatch
        let nearby = app.switches["enableNearbyAdvice"].firstMatch
        XCTAssertTrue(bg.waitForExistence(timeout: 6))
        XCTAssertEqual(bg.value as? String, "0")
        for _ in 0..<2 where !nearby.exists { app.swipeUp() }
        XCTAssertEqual(nearby.value as? String, "0")
        capture("Footprint preferences", app)
        app.buttons["完成"].firstMatch.tap()
        XCTAssertTrue(app.buttons["saveHere"].waitForExistence(timeout: 8))
    }
}
#endif
