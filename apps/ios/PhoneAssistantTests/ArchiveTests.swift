import XCTest
@testable import PhoneAssistant

@MainActor
final class ArchiveTests: XCTestCase {
    private let expense = Expense(title: "小店午餐", fen: 2500, kind: .food)
    private let habit = DayActivity(title: "阅读", unit: .minutes, amount: 3000)
    private let agenda = AgendaItem(title: "明早交材料", rule: .daily)

    private func fixture() async throws -> ArchiveFile {
        let book = DayBook(url: nil)
        _ = try await book.save([expense])
        _ = try await book.save([habit])
        _ = try await book.save([agenda])
        return try await book.archive()
    }
    func testCiphertextAuthenticatesFileAndKey() async throws {
        let a = try await fixture()
        let b = try await fixture()
        XCTAssertEqual(a.key.utf8.count, 44)
        XCTAssertNotEqual(a.key, b.key)
        XCTAssertNotEqual(a.bytes, b.bytes)
        XCTAssertNil(a.bytes.range(of: Data(expense.title.utf8)))
        XCTAssertNil(a.bytes.range(of: Data(a.key.utf8)))
        XCTAssertEqual(a.count, 3)
        for corrupt in [Data(a.bytes.dropLast()), Data(a.bytes.dropFirst()), a.bytes + Data([1])] {
            XCTAssertThrowsError(try BookArchive.open(corrupt, key: a.key))
        }
        var altered = a.bytes
        altered[64] ^= 1
        XCTAssertThrowsError(try BookArchive.open(altered, key: a.key))
        XCTAssertThrowsError(try BookArchive.open(a.bytes, key: b.key))
        XCTAssertThrowsError(try BookArchive.open(a.bytes, key: "short"))
        XCTAssertThrowsError(try BookArchive.open(Data(count: BookArchive.maxBytes+1), key: a.key))
        var unsafe = try BookArchive.open(a.bytes, key: a.key)
        unsafe.expenses.append(unsafe.expenses[0])
        XCTAssertThrowsError(try unsafe.sealed())
    }

    func testImportPreservesEditsAndTombstonesRestoresOnlyPausedReminders() async throws {
        let target = DayBook(url: nil)
        var kept = expense
        kept.fen = 1700
        _ = try await target.save([kept])
        let deleted = try await target.save([habit])
        try await target.remove(deleted[0])
        let file = try await fixture()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pabook")
        defer { try? FileManager.default.removeItem(at: url) }
        try file.bytes.write(to: url)
        let p = try await target.previewArchive(at: url, key: file.key)
        XCTAssertEqual(p.skipped, 2)
        XCTAssertEqual(p.agendaCount, 1)
        let before = try await target.list(AgendaItem.self)
        XCTAssertTrue(before.isEmpty)
        let count = try await target.restoreArchive(p, choice: RestoreChoice())
        XCTAssertEqual(count, 1)
        let alerts = try await target.list(AgendaItem.self)
        XCTAssertEqual(alerts.count, 1)
        XCTAssertTrue(alerts[0].paused)
        XCTAssertNotEqual(alerts[0].ticket, agenda.ticket)
        XCTAssertNil(alerts[0].next(after: Date()))
        let expenses = try await target.list(Expense.self)
        XCTAssertEqual(expenses.map(\.fen), [1700])
        let habits = try await target.list(DayActivity.self)
        XCTAssertTrue(habits.isEmpty)
        let replay = try await target.previewArchive(file.bytes, key: file.key)
        XCTAssertEqual(replay.skipped, 3)
        XCTAssertEqual(RestoreChoice().count(replay), 0)
    }

    func testRestoreRollsBackIfChangedMidPreviewAndCannotInheritNewSyncGrant() async throws {
        let target = DayBook(url: nil)
        let file = try await fixture()
        let first = try await target.previewArchive(file.bytes, key: file.key)
        try await target.enableMirror(binding: "one")
        do { try await target.restoreArchive(first, choice: RestoreChoice()); XCTFail() }
        catch { XCTAssertEqual(error as? ArchiveProblem, .changed) }
        let second = try await target.previewArchive(file.bytes, key: file.key)
        XCTAssertTrue(second.linked)
        do { try await target.restoreArchive(second, choice: RestoreChoice()); XCTFail() }
        catch { XCTAssertEqual(error as? ArchiveProblem, .changed) }
        _ = try await target.save([habit])
        do { try await target.restoreArchive(second, choice: RestoreChoice(includeMirror: true)); XCTFail() }
        catch { XCTAssertEqual(error as? ArchiveProblem, .changed) }
        let before = try await target.mirrorStatus()
        let oldExpenses = try await target.list(Expense.self)
        XCTAssertTrue(oldExpenses.isEmpty)
        XCTAssertEqual(before.pending, 0)
        let third = try await target.previewArchive(file.bytes, key: file.key)
        try await target.pauseMirror(binding: "one")
        do { try await target.restoreArchive(third, choice: RestoreChoice(includeMirror: true)); XCTFail() }
        catch { XCTAssertEqual(error as? ArchiveProblem, .changed) }
        let fourth = try await target.previewArchive(file.bytes, key: file.key)
        let count = try await target.restoreArchive(fourth, choice: RestoreChoice(includeMirror: true))
        XCTAssertEqual(count, 2)
        let after = try await target.mirrorStatus()
        XCTAssertEqual(after.pending, 1)
        XCTAssertFalse(after.enabled)
    }

    func testTenThousandRowBackupAndRestore() async throws {
        let source = DayBook(url: nil)
        for _ in 0..<20 { _ = try await source.save((0..<500).map { _ in Expense(title: "早餐", fen: 1250) }) }
        let start = DispatchTime.now().uptimeNanoseconds
        let file = try await source.archive()
        let middle = DispatchTime.now().uptimeNanoseconds
        let target = DayBook(url: nil)
        let p = try await target.previewArchive(file.bytes, key: file.key)
        let ready = DispatchTime.now().uptimeNanoseconds
        let count = try await target.restoreArchive(p, choice: RestoreChoice())
        let end = DispatchTime.now().uptimeNanoseconds
        XCTAssertEqual(count, 10000)
        let second = try await target.previewArchive(file.bytes, key: file.key)
        XCTAssertEqual(second.skipped, 10000)
        print(String(format: "iOS archive 10k %.2fMiB export=%.1fms preview=%.1fms restore=%.1fms",
                     Double(file.bytes.count)/1_048_576, Double(middle-start)/1e6, Double(ready-middle)/1e6, Double(end-ready)/1e6))
    }
}
