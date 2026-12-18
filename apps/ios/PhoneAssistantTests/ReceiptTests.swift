import XCTest
import UIKit
@testable import PhoneAssistant

final class ReceiptTests: XCTestCase {
    func testLabelWinsOverDiscountOrderAndBalance() throws {
        let result = try ReceiptParser.read([
            "微信支付", "支付成功", "订单金额 ￥50.50", "商户名称：小桥咖啡", "支付时间 2025年12月31日 08:44:09",
            "优惠 ¥ 8.00", "余额 ¥352.88", "实付金额", "￥ 42.50", "订单号 287199998888"
        ])
        XCTAssertEqual(result.expense.fen, 4250)
        XCTAssertEqual(result.expense.title, "小桥咖啡")
        XCTAssertEqual(result.expense.kind, .food)
        XCTAssertTrue(result.hasDate)
        XCTAssertEqual(BookPeriod.calendar.component(.minute, from: result.expense.date), 44)
        XCTAssertEqual(BookPeriod.calendar.component(.day, from: result.expense.date), 31)
    }
    func testNegativeOutgoingAndThousands() throws {
        let reading = try ReceiptParser.read(["支付宝", "−1,020.04", "交易成功", "商家简称", "地铁服务站"])
        XCTAssertEqual(reading.expense.fen, 102004)
        XCTAssertEqual(reading.expense.kind, .transport)
        XCTAssertFalse(reading.hasDate)
        let clean = try ReceiptParser.read(["微信支付", "支付成功", "¥ 3.80", "支付方式", "零钱"])
        XCTAssertEqual(clean.expense.fen, 380)
        XCTAssertFalse(clean.hasTitle)
    }
    func testUnsafeAmbiguitiesAndNonExpensesNeverProduceEntry() {
        for message in ["已退款", "退款成功", "收款成功", "支付失败", "美元", "商家已退回", "付款失败", "收入", "USD", "€"] {
            XCTAssertThrowsError(try ReceiptParser.read(["付款成功", message, "实付金额 ¥3.20"])) { error in
                XCTAssertEqual(error as? ReceiptProblem, .notExpense)
            }
        }
        for rows in [
            ["支付成功", "￥1.234"], ["支付成功", "¥12,90"], ["支付成功", "+13.00"], ["¥17.98"],
            ["支付成功", "原价 ¥36.00", "优惠 ¥12.50", "余额 ¥83.92"], ["交易成功", "订单号 12345678"],
            ["订单金额 19.90"], ["实付 ¥1O.58"], ["实付金额 ¥0.00"], ["支付成功", "¥1000.01", "¥99.00"],
            ["实付 ¥1", "实付 ¥2"], ["实付款", "18 000 000 000"], ["支付成功", "5.4.8"]
        ] {
            XCTAssertThrowsError(try ReceiptParser.read(rows), rows.description)
        }
    }
    func testInvalidDateAndAccountNeverBecomeMatchingMetadata() throws {
        let date = Date()
        let read = try ReceiptParser.read(["支付成功", "实际付款 ￥99.90", "商家 1234567李", "支付时间 2024-02-31 00:00:00"], now: date)
        XCTAssertFalse(read.hasDate)
        XCTAssertEqual(read.expense.date, date)
        XCTAssertFalse(read.hasTitle)
    }
    @MainActor func testDuplicateWarningRequiresManualSave() async throws {
        let book = DayBook(url: nil)
        let read = try ReceiptParser.read(["支付成功", "¥10.05", "付款时间 2024-01-02 23:59:00"])
        let prior = try await book.mayDuplicate(read)
        XCTAssertFalse(prior)
        _ = try await book.save([read.expense])
        let repeated = try await book.mayDuplicate(read)
        XCTAssertTrue(repeated)
        let other = try ReceiptParser.read(["支付成功", "¥10.05", "付款时间 2024-01-02 20:00:00"])
        let distant = try await book.mayDuplicate(other)
        XCTAssertFalse(distant)
        let all = try await book.list(Expense.self)
        XCTAssertEqual(all.count, 1)
    }
    @MainActor func testScreenshotDownsamplingAndVision() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 1040, height: 1700)
        let data = UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            let rows = ["支付成功", "实付金额  42.50", "商户名称  清晨咖啡", "订单金额  50.00", "优惠  7.50"]
            for (i, row) in rows.enumerated() {
                (row as NSString).draw(at: CGPoint(x: 90, y: 200 + i*160),
                    withAttributes: [.font: UIFont.systemFont(ofSize: 64, weight: .medium), .foregroundColor: UIColor.black])
            }
        }
        let pipeline = PicturePipeline()
        let photo = ChosenPhoto(data: data)
        let thumb = try await pipeline.image(from: photo, longEdge: 400)
        XCTAssertEqual(thumb.height, 400)
        XCTAssertEqual(thumb.width, 245, accuracy: 1)
        let start = DispatchTime.now().uptimeNanoseconds
        let read = try await pipeline.receipt(photo)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        XCTAssertEqual(read.expense.fen, 4250)
        print(String(format: "iOS receipt Vision synthetic screenshot %.1fms", ms))
    }

    @MainActor func testBadImageIsRejected() async {
        do {
            _ = try await PicturePipeline.shared.image(from: ChosenPhoto(data: Data("bad image".utf8)))
            XCTFail("invalid image accepted")
        } catch { XCTAssertTrue(error is PhotoProblem) }
    }
}
