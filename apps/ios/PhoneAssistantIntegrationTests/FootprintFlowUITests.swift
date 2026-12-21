import XCTest
import CoreLocation

#if targetEnvironment(simulator)
// The dedicated runner has seeded only generated media on a fresh simulator.
@MainActor
final class FootprintFlowUITests: XCTestCase {
    private let app = XCUIApplication()

    private func capture(_ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.lifetime = .keepAlways
        shot.name = name
        add(shot)
    }

    private func reveal(_ control: XCUIElement, _ title: String, attempts: Int = 5) {
        for _ in 0..<attempts where !control.isHittable {
            if app.keyboards.firstMatch.exists {
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.73, dy: 0.39))
                let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.73, dy: 0.16))
                start.press(forDuration: 0.08, thenDragTo: end)
            } else { app.swipeUp() }
        }
        XCTAssertTrue(control.isHittable, "Missing " + title)
    }

    private func open() {
        #if TRIP_CHINESE
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        #else
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        #endif
        app.launch()
        let today = app.tabBars.buttons["今日"]
        XCTAssertTrue(today.waitForExistence(timeout: 18))
        today.tap()
        let entry = app.buttons["openFootprintMap"]
        reveal(entry, "map entry")
        let began = ProcessInfo.processInfo.systemUptime
        entry.tap()
        XCTAssertTrue(app.buttons["selectMapPoint"].waitForExistence(timeout: 12))
        print(String(format: "TRIP_UI map-controls=%.3fs", ProcessInfo.processInfo.systemUptime - began))
    }

    private func pickPhotoAndVideo() {
        let picker = app.buttons["chooseTripMedia"]
        reveal(picker, "media picker")
        picker.tap()
        let items = app.images.matching(identifier: "PXGGridLayout-Info")
        if !items.element(boundBy: 1).waitForExistence(timeout: 30) {
            let loading = app.navigationBars["PUPickerUnavailableView"]
            let cancel = loading.buttons["Cancel"]
            let spinner = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Loading")).firstMatch
            guard loading.exists, spinner.exists, cancel.isHittable else { return XCTFail("Photos grid missing") }
            cancel.tap()
            XCTAssertTrue(loading.waitForNonExistence(timeout: 8))
            picker.tap()
            XCTAssertTrue(items.element(boundBy: 1).waitForExistence(timeout: 30))
        }
        capture("Photo and movie selection")
        for index in 0...1 {
            let box = items.element(boundBy: index).frame
            XCTAssertTrue(app.frame.contains(box) && box.width > 50 && box.height > 50)
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: box.midX - app.frame.minX, dy: box.midY - app.frame.minY)).tap()
        }
        let add = app.buttons.matching(NSPredicate(format: "identifier == 'Add' OR label BEGINSWITH 'Add' OR label == 'Done'")).firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        XCTAssertTrue(add.isEnabled)
        let began = ProcessInfo.processInfo.systemUptime
        add.tap()
        XCTAssertTrue(items.firstMatch.waitForNonExistence(timeout: 12))
        XCTAssertTrue(app.buttons["savedPhoto"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["savedMovie"].waitForExistence(timeout: 20))
        print(String(format: "TRIP_UI photo-movie=%.3fs", ProcessInfo.processInfo.systemUptime - began))
    }

    func testPinMediaReopenAndPlay() {
        continueAfterFailure = false
        let origin = CLLocation(latitude: 30.25, longitude: 120.15)
        XCUIDevice.shared.location = XCUILocation(location: origin)
        defer { XCUIDevice.shared.location = nil }
        open()
        let locate = app.buttons["locateOnMap"]
        XCTAssertTrue(locate.waitForExistence(timeout: 8))
        locate.tap()
        let focused = NSPredicate(format: "value == '已定位到当前位置'")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: focused, evaluatedWith: locate)], timeout: 22),
                       .completed, "Expected a new fix and map movement. Status \(String(describing: locate.value))")
        capture("Map after positioning")
        let point = app.coordinate(withNormalizedOffset: CGVector(dx: 0.46, dy: 0.45))
        point.press(forDuration: 1)
        let choose = app.buttons["收藏地点"]
        XCTAssertTrue(choose.waitForExistence(timeout: 6))
        choose.tap()
        let name = app.textFields["spotName"]
        XCTAssertTrue(name.waitForExistence(timeout: 8))
        let pin = app.staticTexts["trailPinCoordinates"]
        XCTAssertTrue(pin.waitForExistence(timeout: 5))
        let coords = pin.label.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard coords.count == 2 else { return XCTFail("Pin summary should expose numeric latitude and longitude") }
        let distance = origin.distance(from: CLLocation(latitude: coords[0], longitude: coords[1]))
        XCTAssertLessThan(distance, 900)
        XCTAssertGreaterThan(distance, 5)
        enter("湖边咖啡馆", in: name)
        let note = app.descendants(matching: .any).matching(identifier: "travelNote").firstMatch
        reveal(note, "note")
        enter("下次坐窗边", in: note)
        pickPhotoAndVideo()
        capture("Mixed media draft")
        let save = app.buttons["saveSpot"]
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(save.waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.buttons["spotCount"].waitForExistence(timeout: 5))
        app.terminate()
        open()
        let count = app.buttons["spotCount"]
        XCTAssertTrue(count.wait(for: \.label, toEqual: "1 个收藏", timeout: 10))
        capture("Map after reopening")
        count.tap()
        let row = app.buttons.matching(identifier: "savedPlace")
            .matching(NSPredicate(format: "label CONTAINS %@", "湖边咖啡馆")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        row.tap()
        XCTAssertTrue(app.staticTexts["detailSpotName"].waitForExistence(timeout: 8))
        let text = app.staticTexts["savedNoteText"]
        reveal(text, "saved text")
        XCTAssertEqual(text.label, "下次坐窗边")
        for (key, preview) in [("savedPhoto", "travelPhoto"), ("savedMovie", "travelPlayer")] {
            let item = app.buttons[key]
            reveal(item, key)
            if key == "savedPhoto" { capture("Text photo and video from storage") }
            item.tap()
            let player = app.descendants(matching: .any).matching(identifier: preview).firstMatch
            XCTAssertTrue(player.waitForExistence(timeout: 10))
            let close = app.buttons["closeTripMedia"]
            XCTAssertTrue(close.waitForExistence(timeout: 8))
            capture(preview)
            close.tap()
            XCTAssertTrue(close.waitForNonExistence(timeout: 8))
        }
        let done = app.buttons["closeSpot"]
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        done.tap()
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        #if TRIP_PROFILE
        let options = XCTMeasureOptions()
        #if TRIP_EXTENDED_PROFILE
        options.iterationCount = 80
        #else
        options.iterationCount = 20
        #endif
        measure(metrics: [XCTClockMetric(), XCTMemoryMetric(application: app)], options: options) {
            row.tap()
            XCTAssertTrue(self.app.buttons["savedPhoto"].waitForExistence(timeout: 6))
            XCTAssertTrue(self.app.buttons["savedMovie"].waitForExistence(timeout: 6))
            done.tap()
            XCTAssertTrue(row.waitForExistence(timeout: 6))
        }
        #endif
        #if TRIP_ONLINE
        checkOnlineCityAndSearch()
        #endif
        #if TRIP_ADVICE
        checkNearbyAdvice()
        #endif
        #if TRIP_JOURNEY
        checkAnotherCity()
        #endif
    }

    // Explicit opt-in for live Apple Maps results. These checks are not a
    // requirement for saving or opening a bookmark without network access.
    private func checkOnlineCityAndSearch() {
        app.buttons["switchTrailMode"].tap()
        let pending = app.buttons["pendingCity"]
        XCTAssertTrue(pending.waitForExistence(timeout: 12))
        XCTAssertTrue(pending.label.contains("杭州"))
        pending.tap()
        let confirm = app.buttons["confirmCity"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 8))
        capture("Confirm first arrival")
        confirm.tap()
        XCTAssertTrue(confirm.waitForNonExistence(timeout: 10))
        let count = app.buttons["cityCount"]
        XCTAssertTrue(count.wait(for: \.label, toEqual: "1 座城市", timeout: 8))
        XCTAssertFalse(pending.exists)
        capture("First city lit")
        app.buttons["lookupPlace"].tap()
        let query = app.textFields["placeLookup"]
        XCTAssertTrue(query.waitForExistence(timeout: 8))
        enter("杭州雷峰塔", in: query)
        app.buttons["runPlaceSearch"].tap()
        let landmark = "(label CONTAINS '雷峰塔' OR label CONTAINS[c] 'Leifeng Pagoda')"
        let region = "(label CONTAINS '杭州' OR label CONTAINS[c] 'Hangzhou')"
        let hit = app.buttons.matching(identifier: "foundPlace")
            .matching(NSPredicate(format: landmark + " AND " + region)).firstMatch
        XCTAssertTrue(hit.waitForExistence(timeout: 25))
        capture("Hangzhou landmark search")
        hit.tap()
        XCTAssertTrue(app.textFields["spotName"].waitForExistence(timeout: 8))
        let name = app.textFields["spotName"].value as? String ?? ""
        XCTAssertTrue(name.contains("雷峰塔") || name.contains("Leifeng Pagoda"))
        let city = app.textFields["trailCityName"]
        let normalized = NSPredicate(format: "value CONTAINS '杭州'")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: normalized, evaluatedWith: city)], timeout: 20), .completed)
        capture("Normalized city after choosing a search result")
        print("TRIP_UI confirmed Hangzhou exactly once and resolved public landmark")
    }

    private func checkNearbyAdvice() {
        app.terminate()
        open()
        app.buttons["footprintSettings"].tap()
        let mode = app.buttons["cityMode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 6))
        mode.tap()
        app.buttons["手动打卡"].firstMatch.tap()
        let nearby = app.switches["enableNearbyAdvice"].firstMatch
        reveal(nearby, "nearby suggestions")
        XCTAssertEqual(nearby.value as? String, "0")
        let toggle = nearby.switches.firstMatch
        if toggle.exists { toggle.tap() } else { nearby.tap() }
        XCTAssertEqual(nearby.value as? String, "1")
        let hours = app.buttons["toggleAdviceHours"]
        reveal(hours, "suggestion schedule")
        hours.tap()
        app.buttons["完成"].firstMatch.tap()
        let locate = app.buttons["locateOnMap"]
        XCTAssertTrue(locate.waitForExistence(timeout: 6))
        locate.tap()
        let centered = NSPredicate(format: "value == '已定位到当前位置'")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: centered, evaluatedWith: locate)], timeout: 22), .completed)
        app.navigationBars["足迹地图"].buttons.firstMatch.tap()
        let chat = app.tabBars.buttons["聊天"]
        XCTAssertTrue(chat.waitForExistence(timeout: 6))
        chat.tap()
        let view = app.buttons["openAdvice"]
        XCTAssertTrue(view.waitForExistence(timeout: 10))
        XCTAssertTrue(view.isHittable)
        let title = app.descendants(matching:.any).matching(identifier: "adviceTitle")
            .matching(NSPredicate(format: "label CONTAINS '湖边咖啡馆'")).firstMatch
        XCTAssertTrue(title.exists)
        capture("Nearby recommendation in the assistant")
        view.tap()
        let detail = app.staticTexts["detailSpotName"]
        XCTAssertTrue(detail.waitForExistence(timeout: 10))
        XCTAssertEqual(detail.label,"湖边咖啡馆")
        app.terminate()
        app.launch()
        XCTAssertTrue(chat.waitForExistence(timeout: 12))
        XCTAssertFalse(view.waitForExistence(timeout: 5))
        print("TRIP_UI opt-in reached matching bookmark and no repeat on relaunch")
    }

    private func checkAnotherCity() {
        app.terminate()
        open()
        #if TRIP_ADVICE
        app.buttons["footprintSettings"].tap()
        app.buttons["cityMode"].tap()
        app.buttons["发现后确认"].firstMatch.tap()
        app.buttons["完成"].firstMatch.tap()
        #endif
        let count = app.buttons["cityCount"]
        XCTAssertTrue(count.wait(for: \.label, toEqual: "1 座城市", timeout: 8))
        let locate = app.buttons["locateOnMap"]
        locate.tap()
        let pending = app.buttons["pendingCity"]
        XCTAssertFalse(pending.waitForExistence(timeout: 4), "Already confirmed city should not reappear")
        XCUIDevice.shared.location = XCUILocation(location: CLLocation(latitude: 29.869, longitude: 121.55))
        locate.tap()
        XCTAssertTrue(pending.waitForExistence(timeout: 25))
        XCTAssertTrue(pending.label.contains("宁波"))
        XCTAssertEqual(count.label, "1 座城市")
        capture("Second city awaiting confirmation")
        app.terminate()
        print("TRIP_UI revisit suppressed and next city held for review")
    }
}

// The dedicated runner withdraws location access while the app is closed.
@MainActor
final class FootprintRevocationUITests: XCTestCase {
    func testAfterPermissionWithdrawal() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()
        let today = app.tabBars.buttons["今日"]
        XCTAssertTrue(today.waitForExistence(timeout: 15))
        today.tap()
        let map = app.buttons["openFootprintMap"]
        for _ in 0..<3 where !map.isHittable { app.swipeUp() }
        XCTAssertTrue(map.waitForExistence(timeout: 8))
        map.tap()
        let city = app.buttons["cityCount"]
        XCTAssertTrue(city.wait(for: \.label, toEqual: "1 座城市", timeout: 10))
        XCTAssertEqual(app.buttons["spotCount"].label, "1 个收藏")
        let locate = app.buttons["locateOnMap"]
        XCTAssertTrue((locate.value as? String)?.contains("无法定位") == true)
        XCTAssertFalse(app.buttons["pendingCity"].waitForExistence(timeout: 3))
        locate.tap()
        let text = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '无法定位'")).firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["selectMapPoint"].isEnabled)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "Access withdrawn with saved history"
        shot.lifetime = .keepAlways
        add(shot)
        // Read local history with no paired host and no location access.
        app.terminate()
        app.launch()
        let input = app.descendants(matching: .any).matching(identifier: "messageInput").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        enter("我去过杭州几次", in: input)
        app.buttons["sendMessage"].tap()
        let open = app.buttons["showSavedTrailAnswer"]
        XCTAssertTrue(open.waitForExistence(timeout: 7))
        let response = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '杭州' AND label CONTAINS '1 条到访记录'")).firstMatch
        XCTAssertTrue(response.waitForExistence(timeout: 6))
        let answer = XCTAttachment(screenshot: app.screenshot())
        answer.name = "Local history answer after location withdrawal"
        answer.lifetime = .keepAlways
        add(answer)
        open.tap()
        XCTAssertTrue(app.buttons["cityBookmarks"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.navigationBars["杭州"].waitForExistence(timeout: 6))
        print("TRIP_UI history lookup and city detail after location denial")
        // One confirmed city, one unvisited bookmark. A review must not
        // include the bookmark or reveal the pending city after revocation.
        app.terminate()
        app.launch()
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        enter("今年去过哪些城市", in: input)
        app.buttons["sendMessage"].tap()
        XCTAssertTrue(open.waitForExistence(timeout: 8))
        let recap = app.staticTexts.matching(NSPredicate(format: "label CONTAINS '1 座城市的到访记录' AND label CONTAINS '杭州'")).firstMatch
        XCTAssertTrue(recap.waitForExistence(timeout: 6))
        open.tap()
        let summary = app.staticTexts["visitWindowSummary"]
        let one = "1 座城市 · 0 个地点 · 1 条到访"
        XCTAssertTrue(summary.wait(for: \.label, toEqual: one, timeout: 10))
        XCTAssertEqual(app.buttons["spotCount"].label, "0 个收藏")
        XCTAssertFalse(app.buttons["pendingCity"].exists)
        let next = app.buttons["nextVisitWindow"]
        XCTAssertFalse(next.isEnabled)
        app.buttons["previousVisitWindow"].tap()
        XCTAssertTrue(summary.wait(for: \.label, toEqual: "这段时间没有到访记录", timeout: 8))
        XCTAssertEqual(city.label, "0 座城市")
        XCTAssertTrue(next.isEnabled)
        next.tap()
        XCTAssertTrue(summary.wait(for: \.label, toEqual: one, timeout: 8))
        app.buttons["closeVisitWindow"].tap()
        XCTAssertTrue(summary.waitForNonExistence(timeout: 5))
        XCTAssertEqual(app.buttons["spotCount"].label, "1 个收藏")
        app.buttons["visitWindowMenu"].tap()
        let month = app.buttons.matching(NSPredicate(format: "identifier == 'visitPeriod-本月' OR label == '本月'")).firstMatch
        XCTAssertTrue(month.waitForExistence(timeout: 6))
        month.tap()
        XCTAssertTrue(summary.wait(for: \.label, toEqual: one, timeout: 8))
        let savedReview = XCTAttachment(screenshot: app.screenshot())
        savedReview.name = "Visit month on the map after permission withdrawal"
        savedReview.lifetime = .keepAlways
        add(savedReview)
        city.tap()
        XCTAssertTrue(app.buttons["visitedCity"].firstMatch.waitForExistence(timeout: 6))
        XCTAssertFalse(app.buttons["pendingCity"].exists)
        print("TRIP_UI calendar summary opened exact period, excluded wishes, stepped back and restored all")
        // The phrase appears in the note only. The user never sends it to
        // a paired service, grants location again or contacts map search.
        app.terminate()
        app.launch()
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        enter("在收藏里搜窗边", in: input)
        app.buttons["sendMessage"].tap()
        let row = app.buttons.matching(identifier: "savedPlace")
            .matching(NSPredicate(format: "label CONTAINS '湖边咖啡馆' AND label CONTAINS '笔记匹配'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        XCTAssertEqual(app.textFields["filterSavedSpots"].firstMatch.value as? String, "窗边")
        let matched = XCTAttachment(screenshot: app.screenshot())
        matched.name = "Local bookmark note search"
        matched.lifetime = .keepAlways
        add(matched)
        row.tap()
        let full = app.staticTexts["savedNoteText"]
        XCTAssertTrue(full.waitForExistence(timeout: 8))
        XCTAssertEqual(full.label, "下次坐窗边")
        print("TRIP_UI note-only phrase reached stored place without location or account")
        // A typed or dictated note must survive denied location access and
        // a switch to manual pin selection, without writing another place.
        app.terminate()
        app.launch()
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        enter("收藏这里，门口有棵大树", in: input)
        app.buttons["sendMessage"].tap()
        XCTAssertTrue(app.staticTexts["pendingTripNote"].waitForExistence(timeout: 10))
        app.buttons["selectMapPoint"].tap()
        let pin = app.buttons["saveMapCenter"]
        XCTAssertTrue(pin.waitForExistence(timeout: 6))
        pin.tap()
        let note = app.textFields["travelNote"]
        for _ in 0..<2 where !note.exists { app.swipeUp() }
        XCTAssertTrue(note.waitForExistence(timeout: 7))
        XCTAssertEqual(note.value as? String, "门口有棵大树")
        app.buttons["cancelTripEdit"].tap()
        XCTAssertTrue(app.staticTexts["pendingTripNote"].waitForExistence(timeout: 6))
        XCTAssertEqual(app.buttons["spotCount"].label, "1 个收藏")
        print("TRIP_UI retained note after location denial, manual pin and cancellation")
        app.terminate()
    }
}
#endif
