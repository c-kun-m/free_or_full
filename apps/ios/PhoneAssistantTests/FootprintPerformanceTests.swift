import XCTest
import MapKit
@testable import PhoneAssistant

private extension FootprintStore {
    func prepareLargeCollection() throws {
        let origin = Date(timeIntervalSince1970: 1_715_774_400) // Fixed mid-month day for calendar benchmarks
        let body = String(repeating: "门口有座花坛，走进去左手边有小桌。点一杯热饮可以在这里坐很久。", count: 4)
        for index in 0..<1_000 {
            let city = TrailCity("样本城市\(index % 40)")
            let spot = SavedSpot(name: "门店\(index)", point: GeoPoint(30 + Double(index % 25) * 0.002,120 + Double(index / 25) * 0.003),
                                 city: city, kind: SpotKind.allCases[index % SpotKind.allCases.count],
                                 savedAt: origin.addingTimeInterval(Double(index)))
            let added = try saveSpot(spot)
            for i in 0..<3 {
                try saveNote(TravelNote(spotID: added.id, date: origin.addingTimeInterval(Double(index + i * 1_200)),
                    text: "\(body)合成记录 \(index) / \(i)"))
            }
        }
    }
}
@MainActor
final class FootprintPerformanceTests: XCTestCase {
    func testThousandSpotsAndThreeThousandVisits() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let db = FootprintStore(root: root)
        let start = ProcessInfo.processInfo.systemUptime
        try await db.prepareLargeCollection()
        let preparation = ProcessInfo.processInfo.systemUptime - start
        await db.close()
        let cold = ProcessInfo.processInfo.systemUptime
        let loaded = try await db.snapshot()
        let coldMS = (ProcessInfo.processInfo.systemUptime - cold) * 1000
        XCTAssertEqual(loaded.spots.count,1_000)
        XCTAssertEqual(loaded.cities.count,40)
        XCTAssertEqual(loaded.cities.reduce(0) { $0 + $1.count },3_000)
        XCTAssertTrue(loaded.spots.allSatisfy { $0.visits == 3 })
        var query = [Double](), reuse = [Double](), filter = [Double](), markers = [Double](), textSearch = [Double](), notes = [Double]()
        let month = try XCTUnwrap(VisitWindow(.month, at: Date(timeIntervalSince1970: 1_715_774_400)))
        var monthly = [Double]()
        let scope = TrailFilter(city: "样本城市3",status: .visited)
        let search = TrailFilter(term: "门 店 ９９")
        let map = MKCoordinateRegion(center: GeoPoint(30.02,120.06).coordinate,
                                     span: .init(latitudeDelta: 0.12, longitudeDelta: 0.16))
        var markerCount = 0
        for _ in 0..<100 {
            let stamp = ProcessInfo.processInfo.systemUptime
            let view = try await db.snapshot(refresh: true)
            let lookup = ProcessInfo.processInfo.systemUptime
            let reused = try await db.snapshot()
            let warm = ProcessInfo.processInfo.systemUptime
            let rows = scope.apply(reused.spots, fix: nil, now: Date())
            let selection = ProcessInfo.processInfo.systemUptime
            let matches = search.apply(reused.spots, fix: nil, now: Date())
            let searched = ProcessInfo.processInfo.systemUptime
            let rendered = MarkerLayout.markers(for: view.spots, stamps: view.cities, region: map, useCities: true)
            let end = ProcessInfo.processInfo.systemUptime
            let noteMatches = try await db.placesWithNote(containing: "合成记录 99")
            let readNotes = ProcessInfo.processInfo.systemUptime
            let window = try await db.visits(during: month)
            let reviewed = ProcessInfo.processInfo.systemUptime
            monthly.append((reviewed - readNotes) * 1000)
            XCTAssertEqual(window.spots.count, 1000)
            XCTAssertEqual(window.cities.count, 40)
            XCTAssertEqual(window.visitCount, 3000)
            notes.append((readNotes - end) * 1000)
            XCTAssertEqual(noteMatches.count, 11)
            query.append((lookup - stamp) * 1000)
            reuse.append((warm - lookup) * 1000)
            filter.append((selection - warm) * 1000)
            textSearch.append((searched - selection) * 1000)
            markers.append((end - searched) * 1000)
            markerCount = rendered.count
            XCTAssertLessThanOrEqual(rendered.count,125)
            XCTAssertEqual(rows.count,25)
            XCTAssertEqual(matches.count,11)
        }
        func show(_ label: String, _ samples: [Double]) {
            let s = samples.sorted()
            print(String(format: "TRAIL_BENCH %@ n=%d P50=%.3f P95=%.3f max=%.3f ms", label, s.count, s[49], s[94], s[99]))
        }
        print(String(format:"TRAIL_BENCH 1000 spots + 3000 visits, seed=%.2fs cold=%.3f ms visible=%d", preparation,coldMS,markerCount))
        show("SQLite",query)
        show("warm",reuse)
        show("filter",filter)
        show("search",textSearch)
        show("markers",markers)
        show("notes",notes)
        show("month",monthly)
        // Keep timings in the log. Slow shared CI hosts must not turn a
        // functional correctness run into a flaky pass/fail speed gate.
        await db.close()
    }
}
