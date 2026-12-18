import SwiftUI
import PhotosUI
import CoreTransferable
import UniformTypeIdentifiers
import ImageIO
import Vision

enum PhotoProblem: LocalizedError {
    case unsupported
    var errorDescription: String? { "没有读到可用的静态图片，请重新选择。" }
}

// Read a bounded file while Photos grants access. Do not copy the original
// image, its metadata or the OCR text into the app's persistent files.
struct ChosenPhoto: Transferable, Sendable {
    let data: Data
    static let maximum = 20_000_000
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { received in
            let attributes = try received.file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard attributes.isRegularFile == true, let size = attributes.fileSize, size > 0 else { throw PhotoProblem.unsupported }
            guard size <= maximum else { throw ReceiptProblem.tooLarge }
            let handle = try FileHandle(forReadingFrom: received.file)
            defer { try? handle.close() }
            guard let data = try handle.read(upToCount: maximum + 1), data.count == size else { throw PhotoProblem.unsupported }
            return ChosenPhoto(data: data)
        }
    }

    static func read(_ selection: PhotosPickerItem) async throws -> ChosenPhoto {
        guard let photo = try await selection.loadTransferable(type: ChosenPhoto.self) else { throw PhotoProblem.unsupported }
        return photo
    }
}

// Heavy decoding and Vision run off the main actor. Decode into a bounded,
// oriented thumbnail instead of expanding the original asset to full size.
actor PicturePipeline {
    static let shared = PicturePipeline()

    func image(from photo: ChosenPhoto, longEdge: Int = 1440) throws -> CGImage {
        try Task.checkCancellation()
        guard photo.data.count <= ChosenPhoto.maximum else { throw ReceiptProblem.tooLarge }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(photo.data as CFData, options),
              CGImageSourceGetCount(source) > 0,
              let values = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = values[kCGImagePropertyPixelWidth] as? Int,
              let height = values[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { throw PhotoProblem.unsupported }
        guard max(width, height) <= 24000, width * height <= 90_000_000 else { throw ReceiptProblem.tooLarge }
        let settings: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(120, min(longEdge, 2560)), kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, settings as CFDictionary) else {
            throw PhotoProblem.unsupported
        }
        return image
    }

    func receipt(_ photo: ChosenPhoto) throws -> ReceiptReading {
        let image = try image(from: photo, longEdge: 2400)
        try Task.checkCancellation()
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "en-US"]
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.008
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
        try handler.perform([request])
        try Task.checkCancellation()
        let observations = (request.results ?? []).sorted { $0.boundingBox.midY > $1.boundingBox.midY }
        var rows: [[(box: CGRect, text: String)]] = []
        for item in observations.prefix(180) {
            guard let top = item.topCandidates(1).first, top.confidence >= 0.33 else { continue }
            let pair = (item.boundingBox, top.string)
            if let row = rows.last?.first?.box, abs(row.midY - pair.0.midY) < min(row.height, pair.0.height) * 0.45 {
                rows[rows.count - 1].append(pair)
            } else { rows.append([pair]) }
        }
        let lines = rows.map { $0.sorted { $0.box.minX < $1.box.minX }.map(\.text).joined(separator: " ") }
        return try ReceiptParser.read(lines)
    }
}

struct ReceiptPicker: View {
    @EnvironmentObject private var day: DayModel
    @State private var selection: PhotosPickerItem?
    @State private var issue: String?
    @State private var busy = false
    var body: some View {
        let scanning = busy
        PhotosPicker(selection: $selection, matching: .images, preferredItemEncoding: .current) {
            if scanning { ProgressView() }
            else { Label("识别付款截图", systemImage: "doc.text.viewfinder") }
        }
        .accessibilityIdentifier("scanReceipt")
        .disabled(busy)
        .task(id: selection) {
            guard let choice = selection else { return }
            busy = true
            defer { busy = false; selection = nil }
            do {
                let photo = try await ChosenPhoto.read(choice)
                let reading = try await PicturePipeline.shared.receipt(photo)
                let duplicate = try await day.book.mayDuplicate(reading)
                guard !Task.isCancelled && day.sheet == nil else { return }
                let alert = duplicate ? "当天已有相近支出，可能重复，请核对后再保存。" : ""
                day.sheet = ExpenseDraft(entries: [reading.expense], receiptNotice: alert + reading.notice)
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
        .alert("没有自动记账", isPresented: Binding(get: { issue != nil }, set: { if !$0 { issue = nil } })) {
            Button("手动记一笔") { day.sheet = ExpenseDraft(entries: [Expense()]) }
            Button("关闭", role: .cancel) {}
        } message: { Text(issue ?? "") }
    }
}
