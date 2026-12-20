import XCTest
@testable import PhoneAssistant

private actor InspectBookRemote: BookRemote {
    var heads = [UUID: BookChange]()
    private var sent = [BookMutation]()
    private var seq: Int64 = 0
    var calls = 0
    var loseResponse = false
    func dropNext() { loseResponse = true }
    func requests() -> [BookMutation] { sent }
    func pull(after cursor: Int64) async throws -> BookPage {
        calls += 1
        return BookPage(changes: heads.values.filter { $0.seq > cursor }.sorted { $0.seq < $1.seq },
                        cursor: seq, more: false)
    }
    func push(_ batch: BookBatch) async throws -> BookConfirmation {
        calls += 1
        var receipts = [BookReceipt]()
        for op in batch.operations {
            sent.append(op)
            guard (heads[op.id]?.version ?? 0) == op.base_version else { throw ClientError.http(409, "changed") }
            seq += 1
            heads[op.id] = BookChange(request_id: op.request_id, id: op.id, seq: seq, version: op.base_version+1,
                                      deleted: op.entry == nil, entry: op.entry)
            receipts.append(BookReceipt(request_id: op.request_id, id: op.id, seq: seq,
                                        version: op.base_version+1, deleted: op.entry == nil))
        }
        if loseResponse { loseResponse = false; throw URLError(.networkConnectionLost) }
        return BookConfirmation(receipts: receipts)
    }
    func replace(_ expense: Expense) throws {
        seq += 1
        heads[expense.id] = BookChange(request_id: UUID(), id: expense.id, seq: seq, version: (heads[expense.id]?.version ?? 0)+1,
                                       deleted: false, entry: try ExpenseValue(expense))
    }
}

@MainActor
final class BookMirrorTests: XCTestCase {
    private let host = "test-pairing"
    private let item = Expense(date: Date(timeIntervalSince1970: 1735689600.2), title: "午饭", fen: 3800, kind: .food)
    func testPhoneChannelHasNoWireRepresentationEvenWhenAReceiptIsLost() async throws {
        let local = DayBook(url: nil)
        let remote = InspectBookRemote()
        let sync = BookReplicator(book: local, remote: remote)
        try await local.enableMirror(binding: host)
        var annotated = item
        annotated.channel = .wechat
        var saved = try await local.save([annotated])[0]
        await remote.dropNext()
        do { try await sync.exchange(for: host); XCTFail() } catch is URLError {}
        saved.channel = .alipay
        saved = try await local.save([saved])[0]
        let state = try await local.mirrorStatus()
        XCTAssertEqual(state.pending, 1)
        try await sync.exchange(for: host)
        let requests = await remote.requests()
        XCTAssertEqual(requests.count, 1)
        let wire = String(decoding: try JSONEncoder().encode(requests), as: UTF8.self)
        for absent in ["wechat", "alipay", "channel", "微信", "支付宝"] {
            XCTAssertFalse(wire.contains(absent))
        }
        // Local revisions and protocol versions may differ after local-only changes.
        var copy = try await local.one(Expense.self, id: saved.id)
        XCTAssertEqual(copy, saved)
        saved.channel = nil
        saved = try await local.save([saved])[0]
        let clean = try await local.mirrorStatus()
        XCTAssertEqual(clean.pending, 0)
        saved.title = "冬日午饭"
        saved.channel = .cash
        saved = try await local.save([saved])[0]
        try await sync.exchange(for: host)
        let sent = await remote.requests()
        XCTAssertEqual(sent.map(\.base_version), [0, 1])
        XCTAssertEqual(sent.last?.entry?.title, "冬日午饭")
        var changed = saved
        changed.fen = 2900
        changed.channel = .bankCard
        try await remote.replace(changed)
        try await sync.exchange(for: host)
        copy = try await local.one(Expense.self, id: saved.id)
        XCTAssertEqual(copy?.channel, .cash)
        XCTAssertEqual(copy?.fen, 2900)
        let history = try await local.history(for: saved.id)
        XCTAssertEqual(history.map(\.channel), [.cash,nil,.alipay,.wechat])
        let secondPhone = DayBook(url: nil)
        try await secondPhone.enableMirror(binding: host)
        try await BookReplicator(book: secondPhone, remote: remote).exchange(for: host)
        let fresh = try await secondPhone.one(Expense.self, id: item.id)
        XCTAssertEqual(fresh?.fen, 2900)
        XCTAssertNil(fresh?.channel)
        let encrypted = try await local.archive()
        let preview = try await secondPhone.previewArchive(encrypted.bytes, key: encrypted.key)
        XCTAssertEqual(preview.expenseCount, 0)
        XCTAssertEqual(preview.missingChannelCount, 1)
        XCTAssertEqual(RestoreChoice().count(preview), 0)
        let options = RestoreChoice(expenses: false, fillChannels: true)
        let count = try await secondPhone.restoreArchive(preview, choice: options)
        XCTAssertEqual(count, 1)
        let restored = try await secondPhone.one(Expense.self, id: item.id)
        XCTAssertEqual(restored?.channel, .cash)
        XCTAssertEqual(restored?.fen, fresh?.fen)
        let status = try await secondPhone.mirrorStatus()
        XCTAssertEqual(status.pending, 0)
        try await BookReplicator(book: secondPhone, remote: remote).exchange(for: host)
        let after = await remote.requests()
        XCTAssertEqual(after, sent)
    }

    func testConflictResolutionRetainsLocalPaymentChannel() async throws {
        for usePhone in [false, true] {
            let local = DayBook(url: nil)
            let remote = InspectBookRemote()
            var phone = item
            phone.channel = .wechat
            try await local.save([phone])
            try await local.enableMirror(binding: host)
            var computer = item
            computer.title = "本地资料之外的标题"
            try await remote.replace(computer)
            let sync = BookReplicator(book: local, remote: remote)
            try await sync.exchange(for: host)
            let conflicts = try await local.conflicts(binding: host)
            try await local.choose(XCTUnwrap(conflicts.first), usePhone: usePhone, binding: host)
            try await sync.exchange(for: host)
            let row = try await local.one(Expense.self, id: item.id)
            XCTAssertEqual(row?.channel, .wechat)
            XCTAssertEqual(row?.title, usePhone ? item.title : computer.title)
            let state = try await local.mirrorStatus()
            XCTAssertEqual(state.pending, 0)
            XCTAssertEqual(state.conflicts, 0)
        }
    }

    func testDisabledWrongPairAndPausedGenerateZeroRequests() async throws {
        let local = DayBook(url: nil)
        let remote = InspectBookRemote()
        let worker = BookReplicator(book: local, remote: remote)
        _ = try await local.save([item])
        try await worker.exchange(for: host)
        try await local.enableMirror(binding: host)
        try await worker.exchange(for: "new-device")
        let old = try await local.session(host)
        let lease = try XCTUnwrap(old)
        try await local.pauseMirror(binding: host)
        try await worker.exchange(for: host)
        let count = await remote.calls
        XCTAssertEqual(count, 0)
        try await local.enableMirror(binding: host)
        do { _ = try await local.pendingBatch(lease); XCTFail("old lease was accepted") }
        catch MirrorError.disabled {}
        try await local.pauseMirror(binding: host, detach: true)
        let status = try await local.mirrorStatus()
        XCTAssertFalse(status.attached)
        let existing = try await local.list(Expense.self)
        XCTAssertEqual(existing.count, 1)
    }

    func testLostFirstResponseThenOfflineCorrectionSurvivesRestart() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = DayBook(url: dir.appending(path: "book.sqlite"))
        let remote = InspectBookRemote()
        let worker = BookReplicator(book: local, remote: remote)
        try await local.enableMirror(binding: host)
        var updated = try await local.save([item])[0]
        await remote.dropNext()
        do { try await worker.exchange(for: host); XCTFail() } catch is URLError {}
        let old = try await remote.pull(after: 0)
        updated.fen = 2800
        _ = try await local.save([updated])
        _ = try await local.save([updated])
        await local.close()
        var state = try await local.mirrorStatus()
        XCTAssertEqual(state.pending, 2)
        try await worker.exchange(for: host)
        let submitted = await remote.requests()
        XCTAssertEqual(submitted.map(\.entry?.fen), [3800,2800])
        XCTAssertEqual(submitted.map(\.base_version), [0,1])
        state = try await local.mirrorStatus()
        XCTAssertEqual(state.pending, 0)
        XCTAssertEqual(state.cursor, 2)
        XCTAssertNotNil(state.verified)
        let active = try await local.session(host)
        _ = try await local.merge(old, after: 0, lease: XCTUnwrap(active))
        let onPhone = try await local.list(Expense.self)
        let onDesktop = try await remote.pull(after: 0)
        XCTAssertEqual(onPhone.map(\.fen), [2800])
        XCTAssertEqual(onDesktop.changes.map(\.entry?.fen), [2800])
        try await local.remove(onPhone[0])
        try await worker.exchange(for: host)
        let after = try await remote.pull(after: 0)
        XCTAssertTrue(after.changes[0].deleted)
        XCTAssertNil(after.changes[0].entry)
        await local.close()
    }
    func testOldEditsDoNotBackfillOrLeakOnOfflineDeletion() async throws {
        let local = DayBook(url: nil)
        var current = try await local.save([item])[0]
        current.fen = 1088
        let newest = try await local.save([current])[0]
        try await local.enableMirror(binding: host)
        let active = try await local.session(host)
        let lease = try XCTUnwrap(active)
        let first = try await local.pendingBatch(lease)
        XCTAssertEqual(first.operations.map(\.entry?.fen), [1088])
        try await local.remove(newest)
        let batch = try await local.pendingBatch(lease)
        XCTAssertEqual(batch.operations.map(\.action), ["delete"])
        XCTAssertNil(batch.operations[0].entry)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(batch), as: UTF8.self).contains("午饭"))
    }
    func testConflictPreservesBothUntilExplicitChoice() async throws {
        for keepPhone in [true,false] {
            let local = DayBook(url: nil)
            let remote = InspectBookRemote()
            let worker = BookReplicator(book: local, remote: remote)
            var mine = try await local.save([item])[0]
            try await local.enableMirror(binding: host)
            try await worker.exchange(for: host)
            var theirs = mine
            theirs.fen = 2000
            mine.fen = 1300
            _ = try await local.save([mine])
            try await remote.replace(theirs)
            try await worker.exchange(for: host)
            let conflicts = try await local.conflicts(binding: host)
            let conflict = try XCTUnwrap(conflicts.first)
            XCTAssertEqual(conflict.local?.fen, 1300)
            XCTAssertEqual(conflict.remote.entry?.fen, 2000)
            let requests = await remote.requests()
            XCTAssertEqual(requests.count, 1)
            try await local.choose(conflict, usePhone: keepPhone, binding: host)
            do { try await local.choose(conflict, usePhone: false, binding: host); XCTFail() }
            catch MirrorError.changed {}
            try await worker.exchange(for: host)
            let onPhone = try await local.list(Expense.self)
            let onDesktop = try await remote.pull(after: 0)
            XCTAssertEqual(onPhone.first?.fen, keepPhone ? 1300 : 2000)
            XCTAssertEqual(onPhone.first?.fen, onDesktop.changes.first?.entry?.fen)
            let final = try await local.mirrorStatus()
            XCTAssertEqual(final.pending + final.conflicts, 0)
        }
    }
    func testDiskAndOutboxPerformanceWithTenThousandRows() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let local = DayBook(url: dir.appending(path: "perf.sqlite"))
        let start = Date(timeIntervalSince1970: 1735689600)
        for page in 0..<20 {
            let group = (0..<500).map { n in
                Expense(date: start.addingTimeInterval(TimeInterval(page*500+n)*60), title: "今日午饭", fen: 1000, kind: .food)
            }
            _ = try await local.save(group)
        }
        let begin = DispatchTime.now().uptimeNanoseconds
        try await local.enableMirror(binding: host)
        let seed = Double(DispatchTime.now().uptimeNanoseconds-begin)/1e6
        let period = DateInterval(start: start, duration: 86400)
        var reads: [Double] = [], writes: [Double] = []
        for index in 0...100 {
            let t = DispatchTime.now().uptimeNanoseconds
            let (_, rows) = try await local.overview(period, count: 50)
            let mid = DispatchTime.now().uptimeNanoseconds
            var change = rows[0]
            change.fen += 1
            _ = try await local.save([change])
            let end = DispatchTime.now().uptimeNanoseconds
            if index > 0 {
                reads.append(Double(mid-t)/1e6)
                writes.append(Double(end-mid)/1e6)
            }
        }
        reads.sort()
        writes.sort()
        let state = try await local.mirrorStatus()
        XCTAssertEqual(state.pending, 10101)
        print(String(format: "iOS daybook disk 10k n=100 seed=%.2fms read P50=%.2fms P95=%.2fms P99=%.2fms write+outbox P50=%.2fms P95=%.2fms P99=%.2fms", seed,
                     reads[49],reads[94],reads[98],writes[49],writes[94],writes[98]))
        try await local.pauseMirror(binding: host, detach: true)
        await local.close()
    }

    func testRemoteChangesNoEchoAndCorruptPageRollsBack() async throws {
        let local = DayBook(url: nil)
        let remote = InspectBookRemote()
        let worker = BookReplicator(book: local, remote: remote)
        try await local.enableMirror(binding: host)
        try await remote.replace(item)
        let page = try await remote.pull(after: 0)
        let malformed = BookPage(changes: page.changes + page.changes, cursor: 1, more: false)
        let active = try await local.session(host)
        do { try await local.merge(malformed, after: 0, lease: XCTUnwrap(active)); XCTFail() }
        catch MirrorError.invalid {}
        let empty = try await local.list(Expense.self)
        XCTAssertTrue(empty.isEmpty)
        try await worker.exchange(for: host)
        var change = item
        change.fen = 123
        try await remote.replace(change)
        try await worker.exchange(for: host)
        let writes = await remote.requests()
        XCTAssertTrue(writes.isEmpty)
        let final = try await local.list(Expense.self)
        XCTAssertEqual(final.first?.fen, 123)
        let saved = try await local.history(for: item.id)
        XCTAssertEqual(saved.first?.fen, 3800)
    }
}
