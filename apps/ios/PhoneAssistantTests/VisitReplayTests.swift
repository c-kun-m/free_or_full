import XCTest
@testable import PhoneAssistant

@MainActor
final class VisitReplayTests: XCTestCase {
    private let date = Date()
    private let here = GeoPoint(30.25, 120.15)
    private let city = TrailCity("杭州")

    private func prepare(_ seconds: Double = 1_500, moved: Bool = false) async throws
        -> (VisitBuffer, FootprintStore, FootprintPreferences) {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let buffer = VisitBuffer(root: root.appending(path: "inbox"))
        let db = FootprintStore(root: root.appending(path: "history"))
        let since = date.addingTimeInterval(-86_400)
        let prefs = FootprintPreferences(mode: .automatic, monitorVisits: true, since: since, automaticFrom: since)
        let start = ArrivalEvidence(source: .visit, point: here, arrival: date.addingTimeInterval(-seconds), accuracy: 25)
        let end = ArrivalEvidence(source: .visit, point: moved ? GeoPoint(30.251,120.151) : here, arrival: start.arrival,
                                  departure: date, accuracy: 30)
        // Simulate out-of-order arrival and a duplicate notification while locked.
        for e in [end,start,end] { try await buffer.enqueue(e, at: date) }
        return (buffer,db,prefs)
    }

    func testDelayedPairWithReplayedDepartureOnlyLooksUpSameCoordinateOnce() async throws {
        let (buffer, db, prefs) = try await prepare()
        var requests = 0
        let report = try await VisitReplay.process(inbox: buffer, store: db, preferences: prefs,
            now: { self.date }, authorized: { true }) { _ in requests += 1; return self.city }
        XCTAssertEqual(report.lastLit, city)
        XCTAssertEqual(requests, 1)
        let after = try await db.snapshot()
        XCTAssertEqual(after.cities.map(\.count), [1])
        XCTAssertTrue(after.pending.isEmpty)
        let again = try await VisitReplay.process(inbox: buffer, store: db, preferences: prefs,
            now: { self.date }, authorized: { true }) { _ in XCTFail("Duplicate lookup"); return nil }
        XCTAssertFalse(again.hasWork)
    }

    func testPassingThroughCannotTriggerMapRequestOrPendingCard() async throws {
        let (buffer, db, prefs) = try await prepare(65)
        let report = try await VisitReplay.process(inbox: buffer, store: db, preferences: prefs,
            now: { self.date }, authorized: { true }) { _ in XCTFail("Short visit sent to Maps"); return nil }
        XCTAssertFalse(report.waitingForMaps)
        let after = try await db.snapshot()
        let remaining = try await buffer.load()
        XCTAssertTrue(after.cities.isEmpty && after.pending.isEmpty && remaining.isEmpty)
    }

    func testFirstLookupFailsThenResumesWithConflictingCities() async throws {
        let (buffer, db, prefs) = try await prepare(moved: true)
        var requests = 0
        let delayed = try await VisitReplay.process(inbox: buffer, store: db, preferences: prefs,
            now: { self.date }, authorized: { true }) { _ in
            requests += 1
            if requests == 1 { throw URLError(.notConnectedToInternet) }
            return self.city
        }
        XCTAssertTrue(delayed.waitingForMaps)
        XCTAssertEqual(requests, 1)
        let remaining = try await buffer.load()
        XCTAssertEqual(remaining.count, 2)
        let retry = VisitBuffer(root: await buffer.root)
        let resumed = FootprintStore(root: db.root)
        let report = try await VisitReplay.process(inbox: retry, store: resumed, preferences: prefs,
            now: { self.date }, authorized: { true }) { point in point == self.here ? TrailCity("绍兴") : self.city }
        XCTAssertNil(report.lastLit)
        let data = try await resumed.snapshot()
        XCTAssertEqual(data.pending.map(\.uncertain), [true])
        XCTAssertTrue(data.cities.isEmpty)
    }

    func testAutomaticModeOnlyAppliesToVisitsThatStartedAfterConsent() async throws {
        let (buffer, db, settings) = try await prepare()
        var prefs = settings
        prefs.automaticFrom = date.addingTimeInterval(-100)
        let report = try await VisitReplay.process(inbox: buffer, store: db, preferences: prefs,
            now: { self.date }, authorized: { true }) { _ in self.city }
        let data = try await db.snapshot()
        XCTAssertNil(report.lastLit)
        XCTAssertEqual(data.pending.map(\.city), [city])
        XCTAssertTrue(data.cities.isEmpty)
    }

    func testRevokeDuringGeocodeCannotCommitOrStartAnotherRequest() async throws {
        let (buffer, db, prefs) = try await prepare(moved: true)
        var allowed = true
        var calls = 0
        let report = try await VisitReplay.process(inbox: buffer, store: db, preferences: prefs,
            now: { self.date }, authorized: { allowed }) { _ in
            calls += 1
            allowed = false
            return self.city
        }
        XCTAssertEqual(calls,1)
        XCTAssertNil(report.lastLit)
        let data = try await db.snapshot()
        XCTAssertTrue(data.pending.isEmpty && data.cities.isEmpty)
    }

    func testReenablingMonitoringFiltersEarlierEventsBeforeLookup() async throws {
        let (buffer, db, settings) = try await prepare()
        var prefs = settings
        prefs.since = date
        let report = try await VisitReplay.process(inbox: buffer, store: db, preferences: prefs,
            now: { self.date }, authorized: { true }) { _ in XCTFail("Out-of-scope visit"); return nil }
        XCTAssertNil(report.lastLit)
        let remaining = try await buffer.load()
        XCTAssertTrue(remaining.isEmpty)
    }
}
