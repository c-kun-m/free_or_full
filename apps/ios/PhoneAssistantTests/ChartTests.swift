import XCTest
import UIKit
@testable import PhoneAssistant

@MainActor
final class ChartTests: XCTestCase {
    private func word(_ value: String, _ x: CGFloat, _ y: CGFloat, _ confidence: Float = 1,
                      width: CGFloat = 0.08) -> ChartText {
        ChartText(value: value, box: CGRect(x: x - width / 2, y: y - 0.02, width: width, height: 0.04),
                  confidence: confidence)
    }
    private var labels: [ChartText] { [word("书籍", 0.2, 0.1), word("运动", 0.5, 0.104), word("茶饮", 0.8, 0.095)] }
    private var unit: ChartText { word("单位：元", 0.8, 0.9, 0.5) }
    private var base: [ChartText] { labels + [unit, word("本周支出", 0.2, 0.9)] }
    private var complete: [ChartText] { base + [word("９.３", 0.2, 0.38), word("42.01", 0.5, 0.68), word("0", 0.8, 0.2)] }

    func testFenOrderAndDirection() throws {
        let chart = try ChartReading.read(complete.reversed())
        XCTAssertEqual(chart.columns.map(\.fen), [930, 4201, 0])
        XCTAssertEqual(chart.summary, "运动最高，为 42.01 元。")
        XCTAssertEqual(chart.compare(1, 0), "运动比书籍多 32.71 元。")
        XCTAssertEqual(chart.compare(0, 1), "书籍比运动少 32.71 元。")
        XCTAssertEqual(chart.compare(2, 2), chart.compare(-1, 60))
    }

    func testGapsAreNeverReplacedByNeighboursOrZero() throws {
        for middle in [[], [word("18", 0.5, 0.43, 0.35)], [word("？", 0.5, 0.43)]] {
            let chart = try ChartReading.read(base + [word("70", 0.2, 0.66), word("30", 0.8, 0.5)] + middle)
            XCTAssertEqual(chart.columns.map(\.fen), [7000, nil, 3000])
            XCTAssertEqual(chart.columns[1].amount, "未读到")
            XCTAssertEqual(chart.compare(0, 1), "运动未读到金额，无法计算精确差额。")
            XCTAssertEqual(chart.summary, "已读金额中，书籍最高，为 70 元。")
            XCTAssertEqual(chart.compare(0, 2), "书籍比茶饮多 40 元。")
        }
        let single = try ChartReading.read(base + [word("12", 0.5, 0.4)])
        XCTAssertEqual(single.summary, "可读金额不足两项，无法比较。")
        XCTAssertThrowsError(try ChartReading.read(base))
    }

    func testLocalUnitsAndTiedTop() throws {
        let chart = try ChartReading.read(labels + [word("8 元", 0.2, 0.53), word("8.00元", 0.5, 0.53),
                                                  word("0.05元", 0.8, 0.25)])
        XCTAssertEqual(chart.summary, "书籍、运动并列最高，为 8 元。")
        XCTAssertEqual(chart.compare(0, 1), "书籍和运动金额相同。")
        XCTAssertEqual(chart.compare(1, 2), "运动比茶饮多 7.95 元。")
    }

    func testBorderlineCategoryIsMarkedAndUncertainAmountStaysUnknown() throws {
        let uncertain = [word("服装", 0.2, 0.1, 0.5), word("零食", 0.8, 0.1), unit,
                         word("90", 0.2, 0.41), word("80", 0.8, 0.36, 0.5)]
        let chart = try ChartReading.read(uncertain)
        XCTAssertEqual(chart.columns.map(\.checkName), [true, false])
        XCTAssertEqual(chart.columns.map(\.fen), [9000, nil])
    }

    func testAmbiguousUnitsAndMalformedNumbers() {
        for title in ["单位:美元", "单位 千元", "本季（万元）", "比例％", "JPY", "总额 €", "单位（港币）", "USD 元"] {
            XCTAssertThrowsError(try ChartReading.read(complete + [word(title, 0.54, 0.93)]), title)
        }
        for number in ["10,000", "01", "1..9", "1 3", "17．", "1.012", "0O", "-28", "10万", "$6", "38%",
                       "1.3.4", "100000000", "42美元", "12/9", "30元起", "1e6", "1\n7", "12元10元"] {
            XCTAssertThrowsError(try ChartReading.read(base + [word(number, 0.2, 0.4), word("10", 0.5, 0.3)]), number)
        }
        XCTAssertThrowsError(try ChartReading.read(labels + [word("21", 0.2, 0.6), word("52元", 0.5, 0.7)]))
        XCTAssertThrowsError(try ChartReading.read(base + [unit, word("2", 0.2, 0.3)]))
    }

    func testUnsupportedLayouts() {
        for extra in [word("72", 0.5, 0.79), word("76", 0.32, 0.52), word("56", 0.2, 0.54, width: 0.4),
                      word("10", 0.521, 0.61), word("茶饮", 0.92, 0.1), word("日期", 0.5, 0.5),
                      word("茶饮", 0.37, 0.03), word("项目", 0.3, 0.1, 0.3), word("12", 0.5, 0.5, .nan)] {
            XCTAssertThrowsError(try ChartReading.read(complete + [extra]))
        }
        XCTAssertThrowsError(try ChartReading.read(labels + [unit, word("30", 0.2, 0.3), word("8", 0.5, 0.6)]))
        XCTAssertThrowsError(try ChartReading.read(Array(repeating: unit, count: 40)))
        XCTAssertThrowsError(try ChartReading.read([word("合计", 0.25, 0.2), word("12元", 0.72, 0.2), unit]))
    }

    /// Newly rendered panels are independent of the original evaluation PNGs.
    private func render(_ amounts: [String?]) -> Data {
        let size = CGSize(width: 1200, height: 720)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            func text(_ label: String, x: CGFloat, y: CGFloat) {
                let attributes: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 44, weight: .medium), .foregroundColor: UIColor.black
                ]
                let width = (label as NSString).size(withAttributes: attributes).width
                (label as NSString).draw(at: CGPoint(x: x - width / 2, y: y), withAttributes: attributes)
            }
            text("每月开销", x: 177, y: 36)
            text("单位：元", x: 1050, y: 36)
            for i in amounts.indices {
                let x = (CGFloat(i) + 0.5) * size.width / CGFloat(amounts.count)
                let y: CGFloat = [390, 242, 482, 312][i]
                UIColor(red: 0.15, green: 0.4, blue: 0.7, alpha: 1).setFill()
                context.fill(CGRect(x: x - 86, y: y, width: 172, height: 590 - y))
                if let value = amounts[i] { text(value, x: x, y: y - 80) }
                text(["书籍", "运动", "茶饮", "旅行"][i], x: x, y: 620)
            }
        }
    }

    func testReadNewLayoutsWithVision() async throws {
        let cases: [([String?], [Int64?])] = [
            (["30", "52"], [3000, 5200]),
            (["30", nil, "16"], [3000, nil, 1600]),
            (["30.50", "52", "16", "42"], [3050, 5200, 1600, 4200])
        ]
        for (labels, expected) in cases {
            let photo = ChosenPhoto(data: render(labels))
            let jpeg = try await PicturePipeline.shared.prepareQuestion(photo)
            let start = ContinuousClock.now
            let chart = try await PicturePipeline.shared.readChart(jpeg)
            print("iOS local chart n=\(expected.count) elapsed=\(start.duration(to: .now))")
            XCTAssertEqual(chart.columns.map(\.name), Array(["书籍", "运动", "茶饮", "旅行"].prefix(labels.count)))
            XCTAssertEqual(chart.columns.map(\.fen), expected)
        }
    }
}
