import Foundation
import XCTest
@testable import PhoneAssistant

/// The same fixture builds against the unmodified 0.7 app and the channel-aware app.
/// Each XCTest invocation owns a fresh disk database. No App Group or user record is used.
@MainActor
final class ChannelLoadTests: XCTestCase {
    func testTwoMonthsOnDisk() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: url) }
        let file = url.appending(path: "fixture.sqlite")
        let book = DayBook(url: file)
        var cal = BookPeriod.calendar
        cal.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let today = try XCTUnwrap(cal.date(from: .init(year: 2025, month: 5, day: 7)))
        let april = try XCTUnwrap(cal.date(from: .init(year: 2025, month: 4, day: 16)))
        let march = try XCTUnwrap(cal.date(from: .init(year: 2025, month: 3, day: 16)))
        for page in 0..<20 {
            var rows = [Expense]()
            for local in 0..<500 {
                let i = 500 * page + local
                let date = (i < 5000 ? march : april).addingTimeInterval(Double(i % 5000) * 5)
                let id = try XCTUnwrap(UUID(uuidString: String(format: "201a0300-b48c-421b-822a-%012d", i)))
                var row = Expense(id: id, date: date, title: "合成支出", fen: Int64(1 + (i % 327)),
                                  kind: i % 2 == 0 ? .food : .transport, source: "manual", offsetMinutes: 480)
                #if !LEDGER_REFERENCE
                row.channel = [.wechat, .wechat, .bankCard, .alipay, nil][i % 5]
                #endif
                rows.append(row)
            }
            try await book.save(rows)
        }
        try await book.setPaymentSource(.wechat, enabled: true)
        for i in 0..<300 {
            let body = (i % 3 == 0 ? "退款成功 " : "已扣款 ") + String(i + 20) + " 元"
            let input = PaymentSignal(source: .wechat, title: "微信支付", body: body)
            let status = try await book.receivePayment(input, now: april.addingTimeInterval(40_000 + Double(i)))
            XCTAssertEqual(status, .accepted)
        }
        let count = try await book.paymentCount()
        XCTAssertEqual(count, 300)
        await book.close()
        let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        print("PA_LEDGER_DISK \(try XCTUnwrap(bytes))")
        var requests = [("all", "上个月支出简报")]
        #if !LEDGER_REFERENCE
        requests += [("wechat", "上个月微信支出简报"), ("transport", "上个月微信交通支出简报"),
                     ("empty", "上个月现金支出简报")]
        #endif
        for (name, prompt) in requests {
            guard case .spendingReport(let query) = LocalCommand.parse(prompt) else {
                return XCTFail("Unrecognized benchmark query \(name)")
            }
            // First observation includes re-opening SQLite, not the entire iOS application launch.
            await book.close()
            var ns = [UInt64]()
            var totals = [Int64]()
            var counts = [Int]()
            for iteration in 0...100 {
                let start = DispatchTime.now().uptimeNanoseconds
                let report = try await book.spendingReport(query, at: today, calendar: cal)
                let elapsed = DispatchTime.now().uptimeNanoseconds - start
                XCTAssertFalse(report.text.isEmpty)
                let sums = report.rows.map(\.totals.fen)
                let sizes = report.rows.map(\.totals.count)
                if iteration == 0 {
                    totals = sums
                    counts = sizes
                }
                XCTAssertEqual(totals, sums)
                XCTAssertEqual(counts, sizes)
                ns.append(elapsed)
            }
            let result = LedgerTiming(name: name, counts: counts, fen: totals, ns: ns)
            let encoded = try JSONEncoder().encode(result)
            print("PA_LEDGER_RESULT " + String(decoding: encoded, as: UTF8.self))
        }
        await book.close()
    }
}

private struct LedgerTiming: Encodable {
    let name: String
    let counts: [Int]
    let fen: [Int64]
    let ns: [UInt64]
}
