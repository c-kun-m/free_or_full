import XCTest
@testable import PhoneAssistant

private actor NoticeCounter {
    var calls = 0
    var interruptions = 0
    func notice(slow: Bool = false, count: Int = 1) async throws -> [ResearchNotice] {
        calls += 1
        if slow {
            do { try await Task.sleep(for: .seconds(5)) }
            catch { interruptions += 1; throw error }
        }
        return (0..<count).map {
            ResearchNotice(id: "item-\($0)", title: "研究结果", priority: 1, step: 1, finished_ms: 2, expires_ms: 3)
        }
    }
}

@MainActor
final class ResearchNoticeReaderTests: XCTestCase {
    private let start = Date()
    private func session(_ generation: Int = 1, owner: String = "paired") -> ResearchNoticeReader.Session {
        .init(binding: owner, generation: generation, enabledAt: start)
    }

    func testBurstNeverPollsOnEveryOpeningOrReplaysCachedTitles() async {
        let reader = ResearchNoticeReader(), counter = NoticeCounter()
        let at = ContinuousClock.now
        var count = 0
        for tick in 0..<120 {
            let notices = await reader.read(session: session(), now: at.advanced(by: .milliseconds(100 * tick))) {
                try await counter.notice()
            }
            count += notices.count
        }
        XCTAssertEqual(count, 1)
        let first = await counter.calls
        XCTAssertEqual(first, 1)
        let next = await reader.read(session: session(), now: at.advanced(by: .seconds(30))) {
            try await counter.notice(count: 25)
        }
        XCTAssertEqual(next.count, 24)
        let second = await counter.calls
        XCTAssertEqual(second, 2)
    }

    func testTimeoutCancelsTransportAndLocallyFallsBack() async {
        let reader = ResearchNoticeReader(), counter = NoticeCounter()
        let start = ContinuousClock.now
        let result = await reader.read(session: session(), timeout: .milliseconds(60)) {
            try await counter.notice(slow: true)
        }
        let elapsed = start.duration(to: .now)
        XCTAssertTrue(result.isEmpty)
        XCTAssertLessThan(elapsed, .seconds(2))
        let canceled = await counter.interruptions
        XCTAssertEqual(canceled, 1)
        let again = await reader.read(session: session()) { try await counter.notice() }
        XCTAssertTrue(again.isEmpty)
        let attempts = await counter.calls
        XCTAssertEqual(attempts, 1)
    }

    func testNewSessionOrExplicitNewConsentCannotBeThrottledByPreviousOwner() async {
        let reader = ResearchNoticeReader(), counter = NoticeCounter()
        let enabled = ResearchNoticeReader.Session(binding: "second", generation: 3,
                                                   enabledAt: start.addingTimeInterval(1))
        for user in [session(), session(2), session(2, owner: "second"), session(3, owner: "second"), enabled] {
            let data = await reader.read(session: user) { try await counter.notice() }
            XCTAssertEqual(data.count, 1)
        }
        let unauthorized = await reader.read(session: session(4, owner: "")) { try await counter.notice() }
        XCTAssertTrue(unauthorized.isEmpty)
        let calls = await counter.calls
        XCTAssertEqual(calls, 5)
    }

    func testLateResponseFromOldSessionIsDropped() async throws {
        let reader = ResearchNoticeReader(), counter = NoticeCounter()
        let first = session(), second = session(2)
        let pending = Task {
            await reader.read(session: first) {
                let items = try await counter.notice()
                try await Task.sleep(for: .milliseconds(200))
                return items
            }
        }
        for _ in 0..<100 {
            if await counter.calls > 0 { break }
            try await Task.sleep(for: .milliseconds(1))
        }
        let new = await reader.read(session: second) { try await counter.notice(count: 3) }
        let old = await pending.value
        XCTAssertEqual(new.count, 3)
        XCTAssertTrue(old.isEmpty)
    }
}
