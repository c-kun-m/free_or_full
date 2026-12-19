import CoreGraphics
import Foundation
import Vision

/// Vision uses normalized coordinates measured from the bottom left.
struct ChartText: Sendable {
    let value: String
    let box: CGRect
    let confidence: Float
}

enum ChartProblem: LocalizedError {
    case layout, units, unreadable
    var errorDescription: String? {
        switch self {
        case .layout: "暂时只支持一排 2 至 8 根竖柱，类别在下，金额直接标在柱顶。请裁去坐标刻度和其他图表后再试。"
        case .units: "无法确认金额单位。需要标明「单位：元」，或者每个可见金额都带「元」。"
        case .unreadable: "没有读到可靠的金额。请放大原图核对，不能按柱高猜数字。"
        }
    }
}

/// The labels on the bottom row define the columns. Missing values keep
/// their position. We never fill gaps using bar heights or adjacent text.
struct ChartReading: Sendable {
    struct Column: Identifiable, Sendable, Equatable {
        let name: String
        let fen: Int64?
        let checkName: Bool
        var id: String { name }
        var amount: String { fen.map(Yuan.display) ?? "未读到" }
    }

    let columns: [Column]

    var summary: String {
        let visible = columns.compactMap(\.fen)
        guard visible.count >= 2, let highest = visible.max() else { return "可读金额不足两项，无法比较。" }
        let names = columns.filter { $0.fen == highest }.map(\.name).joined(separator: "、")
        let scope = visible.count == columns.count ? "" : "已读金额中，"
        let tie = columns.filter { $0.fen == highest }.count > 1 ? "并列" : ""
        return "\(scope)\(names)\(tie)最高，为 \(Yuan.display(highest))。"
    }

    func compare(_ left: Int, _ right: Int) -> String {
        guard left != right, columns.indices.contains(left), columns.indices.contains(right) else {
            return "请选择两个不同的类别。"
        }
        let a = columns[left], b = columns[right]
        guard let x = a.fen, let y = b.fen else {
            let missing = [a, b].filter { $0.fen == nil }.map(\.name).joined(separator: "、")
            return "\(missing)未读到金额，无法计算精确差额。"
        }
        if x == y { return "\(a.name)和\(b.name)金额相同。" }
        return "\(a.name)比\(b.name)\(x > y ? "多" : "少") \(Yuan.display(abs(x - y)))。"
    }

    private static func amount(_ text: String, declared: Bool) throws -> Int64 {
        let suffix = text.hasSuffix("元")
        guard declared || suffix else { throw ChartProblem.units }
        var money = suffix ? String(text.dropLast()).trimmingCharacters(in: .whitespaces) : text
        if money.hasPrefix("¥") { money.removeFirst() }
        // Refuse grouping, signs, embedded spaces and more than two decimals.
        guard money.wholeMatch(of: /(?:0|[1-9][0-9]{0,7})(?:\.[0-9]{1,2})?/) != nil else {
            throw ChartProblem.unreadable
        }
        if money == "0" || money == "0.0" || money == "0.00" { return 0 }
        guard let amount = Yuan.parse(money) else { throw ChartProblem.unreadable }
        return amount
    }

    static func read(_ observations: [ChartText]) throws -> ChartReading {
        guard (3...36).contains(observations.count) else { throw ChartProblem.layout }
        var lines: [ChartText] = []
        var declared = false
        let frame = CGRect(x: 0, y: 0, width: 1, height: 1)
        for raw in observations {
            guard raw.box.width > 0, raw.box.height > 0, frame.contains(raw.box),
                  raw.confidence.isFinite, (0...1).contains(raw.confidence), raw.value.utf8.count <= 192
            else { throw ChartProblem.layout }
            let text = raw.value.folding(options: .widthInsensitive, locale: Locale(identifier: "zh_CN"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let compact = text.filter { !$0.isWhitespace }
            if ["单位元", "单位:元", "单位(元)", "单位:人民币元"].contains(compact) {
                guard !declared, raw.box.midY >= 0.7, raw.confidence >= 0.45 else { throw ChartProblem.units }
                declared = true
                continue
            }
            guard !text.isEmpty, !text.contains(where: { "%$€£‰".contains($0) }),
                  !["单位", "美元", "日元", "欧元", "港元", "港币", "万元", "千元", "亿元", "USD", "HKD", "JPY", "EUR"]
                    .contains(where: { compact.uppercased().contains($0) }) else { throw ChartProblem.units }
            lines.append(ChartText(value: text, box: raw.box, confidence: raw.confidence))
        }
        guard let baseline = lines.map(\.box.midY).min(), baseline < 0.26 else { throw ChartProblem.layout }
        let labels = lines.filter { $0.box.midY - baseline < 0.035 }.sorted { $0.box.midX < $1.box.midX }
        guard (2...8).contains(labels.count), Set(labels.map(\.value)).count == labels.count,
              labels.allSatisfy({ label in
                  label.confidence >= 0.5 && label.value.count <= 12 &&
                  label.value.allSatisfy { $0.isLetter || $0 == " " }
              }) else { throw ChartProblem.layout }
        var gap: CGFloat = 1
        for (a,b) in zip(labels, labels.dropFirst()) {
            guard a.box.maxX < b.box.minX else { throw ChartProblem.layout }
            gap = min(gap, b.box.midX - a.box.midX)
        }
        guard gap >= 0.065 else { throw ChartProblem.layout }
        let tolerance = min(gap * 0.28, 0.065)
        var seen: Set<Int> = []
        var values = [Int64?](repeating: nil, count: labels.count)
        var tops = [CGFloat](repeating: 0, count: labels.count)
        for line in lines where line.box.midY - baseline >= 0.035 {
            let text = line.value
            if line.box.midY > 0.78 && text.allSatisfy({ $0.isLetter || $0 == " " }) { continue }
            guard let i = labels.firstIndex(where: { abs($0.box.midX - line.box.midX) <= tolerance }),
                  line.box.minY > labels[i].box.maxY, line.box.width < gap, seen.insert(i).inserted
            else { throw ChartProblem.layout }
            if ["?", "—", "遮挡", "未知"].contains(text) { continue }
            let fen = try amount(text, declared: declared)
            if line.confidence < 0.7 { continue }
            values[i] = fen
            tops[i] = line.box.midY
        }
        guard values.contains(where: { $0 != nil }) else { throw ChartProblem.unreadable }
        // A large reversal can indicate a misread digit or an unsupported
        // layout. This check can only reject a reading, never infer a value.
        for i in values.indices {
            for j in values.indices where tops[i] > tops[j] + 0.06 {
                if let high = values[i], let low = values[j], high <= low { throw ChartProblem.layout }
            }
        }
        return ChartReading(columns: labels.indices.map {
            Column(name: labels[$0].value, fen: values[$0], checkName: labels[$0].confidence < 0.7)
        })
    }
}

extension PicturePipeline {
    func readChart(_ jpeg: Data) throws -> ChartReading {
        guard jpeg.count <= ImageChatUpload.maxBytes else { throw ReceiptProblem.tooLarge }
        let bitmap = try image(from: ChosenPhoto(data: jpeg))
        try Task.checkCancellation()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.minimumTextHeight = 0.008
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: bitmap, orientation: .up).perform([request])
        try Task.checkCancellation()
        let items = request.results ?? []
        guard items.count <= 36 else { throw ChartProblem.layout }
        return try ChartReading.read(items.map { item in
            guard let line = item.topCandidates(1).first else { throw ChartProblem.unreadable }
            return ChartText(value: line.string, box: item.boundingBox, confidence: line.confidence)
        })
    }
}
