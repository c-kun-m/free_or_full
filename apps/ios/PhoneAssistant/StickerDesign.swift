import SwiftUI
import CoreTransferable
import UniformTypeIdentifiers

struct StickerPrompt: Identifiable, Equatable {
    let id = UUID()
    let text: String
    static func parse(_ original: String) -> Self? {
        let input = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let starts = ["帮我做一个表情包","帮我做个表情包","做一个表情包","做个表情包","制作表情包","做表情包"]
        guard let start = starts.first(where: { input.hasPrefix($0) }) else { return nil }
        var message = String(input.dropFirst(start.count)).trimmingCharacters(in:
            .whitespacesAndNewlines.union(CharacterSet(charactersIn: "，：,:“”「」")))
        if message.hasPrefix("文字是") { message.removeFirst(3) }
        return .init(text: String(message.prefix(24)))
    }
}

enum StickerMood: String, CaseIterable, Identifiable {
    case happy = "开心", tired = "困了", surprise = "震惊", angry = "气鼓鼓"
    var id: Self { self }
    var slogan: String {
        switch self {
        case .happy: "收到啦！"
        case .tired: "电量不足"
        case .surprise: "还有这种事？"
        case .angry: "我生气了"
        }
    }
    static func guess(_ caption: String) -> Self {
        if ["怒", "气", "哼", "生气"].contains(where: caption.contains) { return .angry }
        if ["累", "困", "下班", "睡", "晚安", "没电"].contains(where: caption.contains) { return .tired }
        if ["啥", "什么", "啊", "？", "?", "震惊"].contains(where: caption.contains) { return .surprise }
        return .happy
    }
}

enum StickerPaper: String, CaseIterable, Identifiable {
    case peach = "杏桃", aqua = "青柠", sky = "浅蓝", violet = "丁香", clear = "透明"
    var id: Self { self }
    var colors: [Color] {
        switch self {
        case .peach: [Color(red: 1, green: 0.91, blue: 0.77), Color(red: 1, green: 0.66, blue: 0.59)]
        case .aqua: [Color(red: 0.94, green: 1, blue: 0.77), Color(red: 0.39, green: 0.83, blue: 0.74)]
        case .sky: [Color(red: 0.86, green: 0.97, blue: 1), Color(red: 0.47, green: 0.72, blue: 1)]
        case .violet: [Color(red: 1, green: 0.87, blue: 1), Color(red: 0.71, green: 0.64, blue: 0.98)]
        case .clear: [.clear, .clear]
        }
    }
    var paint: LinearGradient { LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing) }
}

enum CaptionEdge: String, CaseIterable, Identifiable {
    case bottom = "底部", top = "顶部", none = "不加字"
    var id: Self { self }
}

struct StickerDesign: Equatable {
    static let side: CGFloat = 320
    var mood: StickerMood = .happy
    var paper: StickerPaper = .peach
    var caption: String
    var edge: CaptionEdge = .bottom
    var size = 38.0
    var fill = true
    var zoom: CGFloat = 1
    var pan: CGSize = .zero
    var pixels = 512

    init(text: String = "") {
        mood = .guess(text)
        caption = text.isEmpty ? mood.slogan : String(text.prefix(24))
    }
    mutating func choose(_ mood: StickerMood) {
        if caption == self.mood.slogan || caption.isEmpty { caption = mood.slogan }
        self.mood = mood
    }
    mutating func recenter() { zoom = 1; pan = .zero }

    // All coordinates are in a 320pt square, independent of the export size.
    // A cover crop never exposes empty pixels, even after a large drag.
    func crop(_ source: CGSize, drag: CGSize = .zero, pinch: CGFloat = 1) -> CGRect {
        let side = Self.side
        guard source.width > 0, source.height > 0 else { return .zero }
        let denominator = fill ? min(source.width, source.height) : max(source.width, source.height)
        let scale = (side / denominator) * max(1, min(4, zoom * pinch))
        func offset(_ value: CGFloat, length: CGFloat) -> CGFloat {
            let margin = abs(side - length) / 2
            return (side - length) / 2 + min(margin, max(-margin, value))
        }
        let w = source.width * scale
        let h = source.height * scale
        return CGRect(x: offset(pan.width + drag.width, length: w), y: offset(pan.height + drag.height, length: h),
                      width: w, height: h)
    }

    mutating func move(by translation: CGSize, source: CGSize) {
        let frame = crop(source, drag: translation)
        pan = CGSize(width: frame.midX - Self.side / 2, height: frame.midY - Self.side / 2)
    }

    @MainActor func render(_ photo: CGImage?) throws -> StickerFile {
        guard [512, 1024].contains(pixels) else { throw PhotoProblem.unsupported }
        let renderer = ImageRenderer(content: StickerArtwork(design: self, photo: photo))
        renderer.scale = CGFloat(pixels) / Self.side
        renderer.isOpaque = false
        guard let image = renderer.uiImage, let data = image.pngData(), !data.isEmpty else { throw PhotoProblem.unsupported }
        return StickerFile(png: data)
    }
}

struct StickerFile: Transferable {
    let png: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { item in item.png }
            .suggestedFileName("贴纸.png")
    }
}
