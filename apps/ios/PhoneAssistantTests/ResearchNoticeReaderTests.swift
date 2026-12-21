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

    func testSameConnectionLiveChangesGetOneDeferredCheckWithoutPolling() async {
        let reader = ResearchNoticeReader()
        let at = ContinuousClock.now, device = session()
        let counter = NoticeCounter()
        XCTAssertNil(reader.deferredCheck(for: device, revision: 1))
        _ = await reader.read(session: device, revision: 1, now: at) { try await counter.notice() }
        XCTAssertNil(reader.deferredCheck(for: device, revision: 1))
        for index in 2...22 {
            let pulse = UInt64(index)
            let hits = await reader.read(session: device, revision: pulse, now: at.advanced(by: .seconds(index))) {
                try await counter.notice()
            }
            XCTAssertTrue(hits.isEmpty)
            XCTAssertEqual(reader.deferredCheck(for: device, revision: pulse), at.advanced(by: .seconds(30)))
        }
        XCTAssertNil(reader.deferredCheck(for: session(2), revision: 22))
        let fresh = await reader.read(session: device, revision: 22, now: at.advanced(by: .seconds(30))) {
            try await counter.notice(count: 2)
        }
        XCTAssertEqual(fresh.count, 2)
        XCTAssertNil(reader.deferredCheck(for: device, revision: 22))
        let calls = await counter.calls
        XCTAssertEqual(calls, 2)
    }

    func testAbandonedRequestCanRecoverWithoutAnotherLiveEvent() async throws {
        let reader = ResearchNoticeReader(), counter = NoticeCounter()
        let at = ContinuousClock.now, device = session()
        let reading = Task {
            await reader.read(session: device, revision: 2, now: at) { try await counter.notice(slow: true) }
        }
        for _ in 0..<200 {
            if await counter.calls > 0 { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        reading.cancel()
        let result = await reading.value
        XCTAssertTrue(result.isEmpty)
        XCTAssertEqual(reader.deferredCheck(for: device, revision: 2), at.advanced(by: .seconds(30)))
        _ = await reader.read(session: device, revision: 2, now: at.advanced(by: .seconds(31))) { try await counter.notice() }
        XCTAssertNil(reader.deferredCheck(for: device, revision: 2))
    }

    func testLiveTransientFailuresRetryOnceAndAnotherCompletionRearmsTheBudget() async {
        let reader = ResearchNoticeReader(), device = session()
        let at = ContinuousClock.now
        _ = await reader.read(session: device, revision: 7, now: at) { throw URLError(.networkConnectionLost) }
        XCTAssertEqual(reader.deferredCheck(for: device, revision: 7), at.advanced(by: .seconds(30)))
        _ = await reader.read(session: device, revision: 7, now: at.advanced(by: .seconds(30))) {
            throw URLError(.notConnectedToInternet)
        }
        XCTAssertNil(reader.deferredCheck(for: device, revision: 7))
        XCTAssertEqual(reader.deferredCheck(for: device, revision: 8), at.advanced(by: .seconds(60)))
        _ = await reader.read(session: device, revision: 8, now: at.advanced(by: .seconds(60))) {
            throw URLError(.timedOut)
        }
        XCTAssertEqual(reader.deferredCheck(for: device, revision: 8), at.advanced(by: .seconds(90)))
        let counter = NoticeCounter()
        let recovered = await reader.read(session: device, revision: 8, now: at.advanced(by: .seconds(90))) {
            try await counter.notice()
        }
        XCTAssertEqual(recovered.count, 1)
        XCTAssertNil(reader.deferredCheck(for: device, revision: 8))
    }

    func testNoAutomaticReattemptForUntrustedUnauthorizedOrEmptyResponses() async {
        let reader = ResearchNoticeReader(), device = session()
        let at = ContinuousClock.now
        _ = await reader.read(session: device, revision: 0, now: at) { throw URLError(.timedOut) }
        XCTAssertNil(reader.deferredCheck(for: device, revision: 0))
        _ = await reader.read(session: device, revision: 1, now: at.advanced(by: .seconds(30))) {
            throw ClientError.certificateMismatch
        }
        XCTAssertNil(reader.deferredCheck(for: device, revision: 1))
        _ = await reader.read(session: device, revision: 2, now: at.advanced(by: .seconds(60))) {
            throw ClientError.http(403, "未授权")
        }
        XCTAssertNil(reader.deferredCheck(for: device, revision: 2))
        _ = await reader.read(session: device, revision: 3, now: at.advanced(by: .seconds(90))) { [] }
        XCTAssertNil(reader.deferredCheck(for: device, revision: 3))
    }

    func testSubscriptionFiltersOldPairingsUnknownHostsAndNonzeroEvents() {
        var watch = ResearchSubscription()
        let signal = EventMessage(event_seq: 0, type: "research.refresh",
                                  payload: EventPayload(task_id: nil, chat_id: nil, version: nil))
        XCTAssertNil(watch.update(binding: "a", supported: true))
        watch.consent = "a"
        XCTAssertNil(watch.update(binding: "a", supported: false))
        XCTAssertFalse(watch.accepts(signal, binding: "a"))
        XCTAssertNil(watch.update(binding: "other", supported: true))
        XCTAssertEqual(watch.update(binding: "a", supported: true), "research on")
        XCTAssertNil(watch.update(binding: "a", supported: true))
        XCTAssertTrue(watch.accepts(signal, binding: "a"))
        XCTAssertFalse(watch.accepts(signal, binding: "other"))
        XCTAssertFalse(watch.accepts(.init(event_seq: 999, type: signal.type, payload: signal.payload), binding: "a"))
        XCTAssertFalse(watch.accepts(.init(event_seq: 0, type: "chat", payload: signal.payload), binding: "a"))
        XCTAssertFalse(watch.accepts(.init(event_seq: 0, type: signal.type,
                                          payload: EventPayload(task_id: "id", chat_id: nil, version: nil)), binding: "a"))
        watch.disconnected()
        XCTAssertFalse(watch.accepts(signal, binding: "a"))
        XCTAssertEqual(watch.update(binding: "a", supported: true), "research on")
        watch.consent = nil
        XCTAssertFalse(watch.accepts(signal, binding: "a"))
        XCTAssertEqual(watch.update(binding: "a", supported: true), "research off")
        XCTAssertNil(watch.update(binding: "a", supported: true))
    }
}
