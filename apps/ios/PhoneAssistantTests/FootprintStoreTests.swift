import XCTest
@testable import PhoneAssistant

@MainActor
final class FootprintStoreTests: XCTestCase {
    private let point = GeoPoint(30.25, 120.15)
    private let city = TrailCity("杭州")
    private var now: Date { Date(timeIntervalSinceNow: -10) }

    private func database() -> FootprintStore {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return FootprintStore(root: root)
    }
    private func spot() -> SavedSpot { SavedSpot(name: "小面馆", point: point, city: city, kind: .food) }
    private func sample(_ duration: TimeInterval? = 1_500, accuracy: Double = 20) -> ArrivalEvidence {
        let end = now
        return ArrivalEvidence(source: .visit, point: point, city: city, arrival: end.addingTimeInterval(-(duration ?? 0)),
                               departure: duration == nil ? nil : end, accuracy: accuracy)
    }

    func testCoordinateAndCityRules() {
        XCTAssertFalse(GeoPoint(.infinity, 0).valid)
        XCTAssertFalse(GeoPoint(12, 181).valid)
        XCTAssertFalse(GeoPoint(95, 0).valid)
        XCTAssertFalse(TrailCity("").valid)
        XCTAssertEqual(TrailCity("朝阳区", province: "北京市").id, TrailCity("北京").id)
        XCTAssertEqual(TrailCity("上海市", province: "上海").id, TrailCity("上海").id)
        XCTAssertEqual(TrailCity("杭州市", province: "浙江省").id, TrailCity("杭州", province: "浙江").id)
        XCTAssertEqual(TrailCity("杭州市").id, "cn||杭州")
        XCTAssertNotEqual(TrailCity("A", province: "B", country: "US").id, TrailCity("A", province: "B", country: "CA").id)
        XCTAssertNotEqual(TrailCity("A", province: "B").id, TrailCity("A", province: "C").id)
        XCTAssertTrue(city.matches("杭州市"))
    }

    func testBookmarkDoesNotLightCityAndVisitsSurviveRelaunch() async throws {
        let db = database()
        let place = try await db.saveSpot(spot())
        var view = try await db.snapshot()
        XCTAssertEqual(view.spots.count, 1)
        XCTAssertTrue(view.cities.isEmpty)
        let earlier = now.addingTimeInterval(-10_000)
        try await db.saveNote(TravelNote(spotID: place.id, date: now, text: "再来"))
        try await db.saveNote(TravelNote(spotID: place.id, date: earlier, text: "初次到店"))
        try await db.saveNote(TravelNote(spotID: place.id, visited: false, text: "加个备注"))
        await db.close()
        view = try await db.snapshot()
        XCTAssertEqual(view.spots.first?.visits, 2)
        XCTAssertEqual(view.cities.count, 1)
        XCTAssertEqual(view.cities.first?.first.timeIntervalSince1970 ?? 0, earlier.timeIntervalSince1970, accuracy: 0.001)
        let notes = try await db.notes(at: place.id)
        XCTAssertEqual(notes.count, 3)
        XCTAssertEqual(notes.last?.text, "初次到店")
        let visits = try await db.visits(in: city.id)
        XCTAssertEqual(visits.count, 2)
    }

    func testMapWithoutProvinceCannotMarkNearbyManuallyLitCityAgain() async throws {
        let db = database()
        let qualified = TrailCity("杭州市", province: "浙江省")
        try await db.saveNote(TravelNote(date: now, city: qualified, point: GeoPoint(30.26, 120.17), origin: .manual))
        await db.close()
        let decision = try await db.consider(sample(), mode: .automatic, backgroundAllowed: true)
        XCTAssertEqual(decision, .skip)
        let fresh = ArrivalEvidence(source: .foreground, point: point, city: city, arrival: now, accuracy: 35)
        let foreground = try await db.consider(fresh, mode: .confirm, backgroundAllowed: false)
        XCTAssertEqual(foreground, .skip)
        let saved = try await db.snapshot()
        XCTAssertTrue(saved.pending.isEmpty)
        XCTAssertEqual(saved.cities.map(\.city.id), [qualified.id])
        XCTAssertEqual(saved.cities.first?.count, 1)
    }

    func testVisitAtQualifiedShopRetiresEarlierUnqualifiedPromptAndStaleConfirmation() async throws {
        let db = database()
        let signal = sample(nil)
        try await db.consider(signal, mode: .confirm, backgroundAllowed: true)
        var place = spot()
        place.city = TrailCity("杭州", province: "浙江")
        let shop = try await db.saveSpot(place)
        let before = try await db.snapshot()
        XCTAssertEqual(before.pending.count, 1, "An unvisited bookmark does not resolve a city arrival")
        try await db.saveNote(TravelNote(spotID: shop.id, date: now))
        let after = try await db.snapshot()
        XCTAssertTrue(after.pending.isEmpty)
        do {
            try await db.confirm(signal, as: city, date: now)
            XCTFail("Old confirmation should be invalidated")
        } catch { XCTAssertEqual(error as? TrailError, .expired) }
        let restored = FootprintStore(root: db.root)
        let decision = try await restored.consider(sample(), mode: .automatic, backgroundAllowed: true)
        XCTAssertEqual(decision, .skip)
        let saved = try await restored.snapshot()
        XCTAssertEqual(saved.cities.map(\.city.id), [shop.city!.id])
    }

    func testAmbiguousMissingProvinceRequiresConfirmationWithoutChangingOldCities() async throws {
        let db = database()
        let town = TrailCity("Springfield", province: "Illinois", country: "US")
        try await db.saveNote(TravelNote(date: now, city: town, point: GeoPoint(39.78, -89.65), origin: .manual))
        let visit = sample()
        let unqualified = TrailCity("Springfield", country: "US")
        let far = ArrivalEvidence(source: .visit, point: GeoPoint(37.20, -93.29), city: unqualified,
                                  arrival: visit.arrival, departure: visit.departure, accuracy: 35)
        let decision = try await db.consider(far, mode: .automatic, backgroundAllowed: true)
        XCTAssertEqual(decision, .ask)
        let saved = try await db.snapshot()
        XCTAssertEqual(saved.cities.map(\.city.id), [town.id])
        let candidate = try XCTUnwrap(saved.pending.first)
        XCTAssertTrue(candidate.uncertain)
        let other = TrailCity("Springfield", province: "Missouri", country: "US")
        try await db.confirm(candidate, as: other, date: now)
        let confirmed = try await db.snapshot()
        XCTAssertEqual(Set(confirmed.cities.map(\.city.id)), [town.id, other.id])
    }

    func testTwoExplicitProvincesAndDifferentCountriesStayDistinct() async throws {
        for other in [TrailCity("同名", province: "乙"), TrailCity("同名", province: "", country: "CA")] {
            let db = database()
            let first = TrailCity("同名", province: "甲")
            try await db.saveNote(TravelNote(date: now, city: first, point: point, origin: .manual))
            var visit = sample()
            visit.city = other
            let outcome = try await db.consider(visit, mode: .automatic, backgroundAllowed: true)
            XCTAssertEqual(outcome, .light)
            let saved = try await db.snapshot()
            XCTAssertEqual(Set(saved.cities.map(\.city.id)), [first.id, other.id])
        }
    }

    func testMapIDsAreUniqueButNamesAreNot() async throws {
        let db = database()
        var a = spot(), b = spot()
        a.mapID = "source-A"; b.mapID = "source-B"
        b.point = GeoPoint(30.32, 120.22)
        try await db.saveSpot(a)
        try await db.saveSpot(b)
        var copy = spot()
        copy.mapID = "source-A"
        do { try await db.saveSpot(copy); XCTFail("duplicate") }
        catch { XCTAssertEqual(error as? TrailError, .duplicate) }
        XCTAssertFalse(a.resembles(b))
        XCTAssertTrue(a.resembles(copy))
        let data = try await db.snapshot()
        XCTAssertEqual(data.spots.count, 2)
    }

    func testSnapshotSeesEditsByAnotherConnectionAndExpiresPendingWithoutWrites() async throws {
        let first = database()
        let second = FootprintStore(root: first.root)
        let initial = try await first.snapshot()
        XCTAssertTrue(initial.spots.isEmpty)
        let saved = try await second.saveSpot(spot())
        let after = try await first.snapshot()
        XCTAssertEqual(after.spots.first?.spot, saved)
        try await first.consider(sample(), mode: .confirm, backgroundAllowed: true)
        let pending = try await first.snapshot()
        let expired = try await first.snapshot(now: Date().addingTimeInterval(4 * 86_400))
        XCTAssertEqual(pending.pending.count, 1)
        XCTAssertTrue(expired.pending.isEmpty)
        try await second.remove(spot: saved)
        let removed = try await first.snapshot()
        XCTAssertTrue(removed.spots.isEmpty)
        await second.close()
        await first.close()
    }

    func testCorrectingAVisitedPlaceSettlesADuplicateCityPromptOnlyForVisits() async throws {
        let db = database()
        var location = spot()
        location.city = nil
        var corrected = try await db.saveSpot(location)
        try await db.consider(sample(), mode: .confirm, backgroundAllowed: true)
        corrected.city = city
        let initial = try await db.saveSpot(corrected)
        let afterBookmark = try await db.snapshot()
        XCTAssertEqual(afterBookmark.pending.count,1)
        var move = initial
        move.city = nil
        var visited = try await db.saveSpot(move, note: TravelNote(spotID: initial.id))
        visited.city = city
        try await db.saveSpot(visited)
        let final = try await db.snapshot()
        XCTAssertTrue(final.pending.isEmpty)
        XCTAssertEqual(final.cities.map(\.city.id),[city.id])
    }

    func testEditingPlaceMovesItsVisitsAndStaleEditorsCannotResurrect() async throws {
        let db = database()
        let start = spot()
        let first = try await db.saveSpot(start, note: TravelNote(spotID: start.id, date: now))
        var moved = first
        moved.city = TrailCity("绍兴")
        let latest = try await db.saveSpot(moved)
        let data = try await db.snapshot()
        XCTAssertEqual(data.cities.map(\.city.name), ["绍兴"])
        do { try await db.saveSpot(first); XCTFail("stale edit") }
        catch { XCTAssertEqual(error as? TrailError, .changed) }
        try await db.remove(spot: latest)
        do { try await db.saveSpot(start); XCTFail("deleted") }
        catch { XCTAssertEqual(error as? TrailError, .changed) }
        let empty = try await db.snapshot()
        XCTAssertTrue(empty.spots.isEmpty && empty.cities.isEmpty)
    }

    func testAtomicValidation() async throws {
        let db = database()
        let start = spot()
        for invalid in [
            TravelNote(spotID: start.id, date: Date().addingTimeInterval(600)),
            TravelNote(spotID: start.id, visited: false, text: "   "),
            TravelNote(spotID: start.id, text: String(repeating: "图", count: 5001)),
            TravelNote(spotID: UUID(), text: "wrong spot")
        ] {
            do { try await db.saveSpot(start, note: invalid); XCTFail("invalid note") }
            catch { XCTAssertEqual(error as? TrailError, .invalid) }
        }
        let data = try await db.snapshot()
        XCTAssertTrue(data.spots.isEmpty)
    }

    func testStandAloneCheckInCanBeCorrectedAndUndone() async throws {
        let db = database()
        var item = try await db.saveNote(TravelNote(date: now, city: city, point: point, origin: .manual))
        item.city = TrailCity("宁波")
        item = try await db.saveNote(item)
        let data = try await db.snapshot()
        XCTAssertEqual(data.cities.map(\.city.title), ["宁波"])
        try await db.remove(note: item)
        let final = try await db.snapshot()
        XCTAssertTrue(final.cities.isEmpty)
    }

    func testPolicyRequiresCompletedConfidentVisit() {
        let anchor = Date()
        let check: (ArrivalEvidence) -> ArrivalDecision = {
            ArrivalPolicy.decide($0, now: anchor, mode: .automatic, backgroundAllowed: true)
        }
        XCTAssertEqual(check(sample(nil)), .ask)
        XCTAssertEqual(check(sample(4 * 60)), .skip)
        XCTAssertEqual(check(sample(15 * 60)), .ask)
        XCTAssertEqual(check(sample(20 * 60)), .light)
        XCTAssertEqual(check(sample(2_400, accuracy: 210)), .ask)
        XCTAssertEqual(check(sample(2_400, accuracy: 5_000)), .skip)
        XCTAssertEqual(check(sample(2_400, accuracy: -1)), .skip)
        var ambiguous = sample()
        ambiguous.uncertain = true
        XCTAssertEqual(check(ambiguous), .ask)
        ambiguous.city = nil
        XCTAssertEqual(check(ambiguous), .resolve)
        let taken = ArrivalEvidence(source: .foreground, point: point, city: city, arrival: now, accuracy: 80)
        XCTAssertEqual(check(taken), .ask)
        var stale = taken
        stale.arrival = anchor.addingTimeInterval(-200)
        XCTAssertEqual(check(stale), .skip)
        XCTAssertEqual(ArrivalPolicy.decide(sample(), now: anchor, mode: .automatic, backgroundAllowed: false), .skip)
        XCTAssertEqual(ArrivalPolicy.decide(sample(), now: anchor, mode: .confirm, backgroundAllowed: true), .ask)
        XCTAssertEqual(ArrivalPolicy.decide(sample(), now: anchor, mode: .manual, backgroundAllowed: true), .skip)
    }

    func testPermissionDowngradeHidesSystemVisitsBeforeUnlockCleanup() async throws {
        let systemOnly = ArrivalCleanup.required(mode: .confirm, authorized: true, monitoring: false)
        let revoked = ArrivalCleanup.required(mode: .automatic, authorized: false, monitoring: true)
        XCTAssertTrue(systemOnly.hides(.visit))
        XCTAssertFalse(systemOnly.hides(.foreground))
        XCTAssertTrue(revoked.hides(.foreground))
        XCTAssertEqual(revoked.including(systemOnly), .all)
        XCTAssertEqual(ArrivalCleanup.required(mode: .manual, authorized: true, monitoring: false), .all)
        let db = database()
        let prior = SavedSpot(name: "爱去的小馆", point: point)
        try await db.saveSpot(prior)
        try await db.consider(sample(), mode: .confirm, backgroundAllowed: true)
        let foreground = ArrivalEvidence(source: .foreground, point: point, city: TrailCity("宁波"), arrival: now, accuracy: 55)
        try await db.consider(foreground, mode: .confirm, backgroundAllowed: false)
        try await db.clearArrivals(onlyVisits: true)
        await db.close()
        let pending = try await db.snapshot()
        XCTAssertEqual(pending.pending.map(\.id), [foreground.id])
        try await db.clearArrivals()
        let cleared = try await db.snapshot()
        XCTAssertTrue(cleared.pending.isEmpty)
        XCTAssertEqual(cleared.spots.first?.id, prior.id)
    }

    func testRevocationErasesTemporaryCityReceiptsAndPreservesUnrelatedFeedback() async throws {
        let db = database()
        let sample = sample()
        let foreground = ArrivalEvidence(source: .foreground, point: point, city: TrailCity("宁波"), arrival: now, accuracy: 35)
        let keys = ["city-" + sample.id, "city-" + foreground.id, "goal-abc", AdvisorPolicy.dailyKey]
        for key in keys { _ = try await db.claimReminder(key, since: .distantPast, now: now) }
        try await db.clearArrivals(onlyVisits: true)
        let removed = try await db.hasReminder(keys[0], after: .distantPast)
        let kept = try await db.hasReminder(keys[1], after: .distantPast)
        XCTAssertFalse(removed)
        XCTAssertTrue(kept)
        try await db.clearArrivals()
        for key in keys {
            let found = try await db.hasReminder(key, after: .distantPast)
            XCTAssertEqual(found, !key.hasPrefix("city-"))
        }
    }

    func testPruneActuallyDeletesExpiredArrivalWithoutNewEvents() async throws {
        let db = database()
        let event = sample()
        try await db.saveSpot(spot())
        try await db.consider(event, mode: .confirm, backgroundAllowed: true)
        _ = try await db.claimReminder("goal-100", since: .distantPast, now: now)
        try await db.expireEvidence(now: now.addingTimeInterval(9 * 86_400))
        // Read back with the *old* time so a time filter alone cannot pass.
        let page = try await db.snapshot(now: now)
        let seen = try await db.hasReminder("goal-100", after: .distantPast)
        XCTAssertFalse(seen)
        XCTAssertTrue(page.pending.isEmpty)
        XCTAssertEqual(page.spots.count, 1)
    }

    func testCancelledProcessingCannotLightARealCity() async throws {
        let db = database()
        let event = sample()
        let work = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await db.consider(event, mode: .automatic, backgroundAllowed: true)
        }
        do { _ = try await work.value; XCTFail("Should stop a cancelled delivery") }
        catch is CancellationError {}
        let state = try await db.snapshot()
        XCTAssertTrue(state.cities.isEmpty && state.pending.isEmpty)
    }

    func testOnlyOneDeliveryAcrossReconnectAndUndo() async throws {
        let db = database()
        let event = sample()
        var partial = event
        partial.departure = nil
        let a = try await db.consider(partial, mode: .automatic, backgroundAllowed: true)
        let b = try await db.consider(event, mode: .automatic, backgroundAllowed: true)
        await db.close()
        let c = try await db.consider(event, mode: .automatic, backgroundAllowed: true)
        XCTAssertEqual([a,b,c], [.ask,.light,.skip])
        let data = try await db.snapshot()
        XCTAssertTrue(data.pending.isEmpty)
        XCTAssertEqual(data.cities.first?.count, 1)
        let rows = try await db.visits(in: city.id)
        let note = try XCTUnwrap(rows.first)
        XCTAssertEqual(note.origin, .automatic)
        try await db.remove(note: note)
        let again = try await db.consider(event, mode: .automatic, backgroundAllowed: true)
        XCTAssertEqual(again, .skip)
    }

    func testChangedCityRequiresConfirmation() async throws {
        let db = database()
        let event = sample()
        var partial = event
        partial.departure = nil
        partial.city = TrailCity("绍兴")
        try await db.consider(partial, mode: .automatic, backgroundAllowed: true)
        let next = try await db.consider(event, mode: .automatic, backgroundAllowed: true)
        XCTAssertEqual(next, .ask)
        let data = try await db.snapshot()
        let confirm = try XCTUnwrap(data.pending.first)
        XCTAssertTrue(confirm.uncertain)
        try await db.confirm(confirm, as: city, date: now)
        do { try await db.confirm(confirm, as: city, date: now); XCTFail("double confirmation") }
        catch { XCTAssertEqual(error as? TrailError, .expired) }
        let updated = try await db.snapshot()
        XCTAssertEqual(updated.cities.count, 1)
        XCTAssertTrue(updated.pending.isEmpty)
    }

    func testShortDepartureWithoutGeocodingRetractsEarlierSuggestionEvenAfterRestart() async throws {
        let db = database()
        var end = sample(110)
        var first = end
        first.departure = nil
        let arrived = try await db.consider(first, mode: .automatic, backgroundAllowed: true)
        XCTAssertEqual(arrived, .ask)
        await db.close()
        // Core Location only provides the coordinates. Short stops bypass
        // reverse geocoding, even if a previous arrival already has a city.
        end.city = nil
        let departed = try await db.consider(end, mode: .automatic, backgroundAllowed: true)
        XCTAssertEqual(departed, .skip)
        let replay = try await db.consider(first, mode: .automatic, backgroundAllowed: true)
        XCTAssertEqual(replay, .skip)
        let page = try await db.snapshot()
        XCTAssertTrue(page.pending.isEmpty && page.cities.isEmpty)
        do {
            try await db.confirm(first, as: city, date: now)
            XCTFail("An expired stop was accepted")
        } catch { XCTAssertEqual(error as? TrailError, .expired) }
    }

    func testLargeJumpWithinOneCityCannotAutomaticallyMarkAVisit() async throws {
        let db = database()
        let end = sample(3_600)
        let start = ArrivalEvidence(source: .visit, point: GeoPoint(point.latitude + 0.20, point.longitude),
                                    city: city, arrival: end.arrival, accuracy: 25)
        try await db.consider(start, mode: .automatic, backgroundAllowed: true)
        let result = try await db.consider(end, mode: .automatic, backgroundAllowed: true)
        let data = try await db.snapshot()
        XCTAssertEqual(result, .ask)
        XCTAssertTrue(data.cities.isEmpty)
        XCTAssertEqual(data.pending.first?.uncertain, true)
    }

    func testCorrectionToAnAlreadyVisitedCityDropsTheWrongPendingItem() async throws {
        let db = database()
        try await db.saveNote(TravelNote(date: now, city: city, point: point, origin: .manual))
        let end = sample()
        var first = end
        first.departure = nil
        first.city = TrailCity("绍兴")
        try await db.consider(first, mode: .automatic, backgroundAllowed: true)
        let final = try await db.consider(end, mode: .automatic, backgroundAllowed: true)
        XCTAssertEqual(final, .skip)
        let data = try await db.snapshot()
        XCTAssertEqual(data.cities.map(\.city.id), [city.id])
        XCTAssertTrue(data.pending.isEmpty)
    }

    func testShortStopDismissalAndRevocation() async throws {
        let db = database()
        let short = sample(120)
        var partial = short
        partial.departure = nil
        try await db.consider(partial, mode: .confirm, backgroundAllowed: true)
        try await db.consider(short, mode: .confirm, backgroundAllowed: true)
        let data = try await db.snapshot()
        XCTAssertTrue(data.pending.isEmpty && data.cities.isEmpty)
        let next = sample()
        try await db.consider(next, mode: .confirm, backgroundAllowed: true)
        try await db.dismiss(next)
        let muted = try await db.consider(sample(3000), mode: .automatic, backgroundAllowed: true)
        XCTAssertEqual(muted, .skip)
        var another = next
        another.arrival = next.arrival.addingTimeInterval(-500)
        another.city = TrailCity("绍兴")
        try await db.consider(another, mode: .confirm, backgroundAllowed: true)
        try await db.clearArrivals(onlyVisits: true)
        let revoked = try await db.snapshot()
        XCTAssertTrue(revoked.pending.isEmpty && revoked.cities.isEmpty)
    }
}
