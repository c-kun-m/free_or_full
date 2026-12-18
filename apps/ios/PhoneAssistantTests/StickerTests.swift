import XCTest
import UIKit
import ImageIO
@testable import PhoneAssistant

final class StickerTests: XCTestCase {
    func testPromptDoesNotRouteGenericChatIntoEditor() throws {
        let prompt = try XCTUnwrap(StickerPrompt.parse("做个表情包，下班啦！"))
        XCTAssertEqual(prompt.text, "下班啦！")
        XCTAssertEqual(StickerDesign(text: prompt.text).mood, .tired)
        XCTAssertNil(StickerPrompt.parse("我想知道怎么做个表情包"))
        var draft = StickerDesign(text: "自定义配字")
        draft.choose(.angry)
        XCTAssertEqual(draft.caption, "自定义配字")
        XCTAssertEqual(StickerDesign(text: String(repeating: "值", count: 40)).caption.count, 24)
    }
    func testDragDoesNotRevealEmptyPixelsInCoverMode() {
        var design = StickerDesign()
        let inputs = [CGSize(width: 640, height: 320), CGSize(width: 50, height: 90)]
        for size in inputs {
            design.recenter()
            for zoom: CGFloat in [0.5, 1, 2, 4, 9] {
                design.zoom = zoom
                for delta: CGFloat in [-1e6, -40, 0, 250, 1e6] {
                    design.move(by: CGSize(width: delta, height: -delta), source: size)
                    let frame = design.crop(size)
                    XCTAssertLessThanOrEqual(frame.minX, 0.0001)
                    XCTAssertLessThanOrEqual(frame.minY, 0.0001)
                    XCTAssertGreaterThanOrEqual(frame.maxX, 319.999)
                    XCTAssertGreaterThanOrEqual(frame.maxY, 319.999)
                }
            }
        }
        design.recenter()
        design.fill = false
        XCTAssertEqual(design.crop(inputs[0]), CGRect(x: 0, y: 80, width: 320, height: 160))
    }

    @MainActor private func rgba(_ image: CGImage, at point: CGPoint) throws -> [UInt8] {
        let piece = try XCTUnwrap(image.cropping(to: CGRect(origin: point, size: CGSize(width: 1, height: 1))))
        var bytes = [UInt8](repeating: 0, count: 4)
        try bytes.withUnsafeMutableBytes { ptr in
            let context = try XCTUnwrap(CGContext(data: ptr.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(piece, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return bytes
    }
    @MainActor func testExportedPNGIsTransparentWhenRequestedAndContainsArtwork() throws {
        var design = StickerDesign()
        design.paper = .clear
        design.edge = .none
        for size in [512, 1024] {
            design.pixels = size
            let output = try design.render(nil)
            let bitmap = try XCTUnwrap(UIImage(data: output.png)?.cgImage)
            XCTAssertEqual(bitmap.width, size)
            XCTAssertEqual(bitmap.height, size)
            XCTAssertEqual(try rgba(bitmap, at: .zero)[3], 0)
            XCTAssertEqual(try rgba(bitmap, at: CGPoint(x: size/2, y: size/2))[3], 255)
        }
    }
    @MainActor func testPhotoPlacementAndFreshExport() throws {
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 240, height: 120)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 120, height: 120))
            UIColor.blue.setFill()
            context.fill(CGRect(x: 120, y: 0, width: 120, height: 120))
        }
        let input = try XCTUnwrap(photo.cgImage)
        var design = StickerDesign()
        design.edge = .none
        design.pan.width = 400
        let left = try design.render(input)
        let one = try XCTUnwrap(UIImage(data: left.png)?.cgImage)
        XCTAssertGreaterThan(try rgba(one, at: CGPoint(x: 256, y: 256))[0], 230)
        design.pan.width = -400
        let right = try design.render(input)
        let two = try XCTUnwrap(UIImage(data: right.png)?.cgImage)
        XCTAssertGreaterThan(try rgba(two, at: CGPoint(x: 256, y: 256))[2], 230)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(right.png as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertNil(properties[kCGImagePropertyGPSDictionary])
    }
    @MainActor func testStickerExportTiming() throws {
        var times: [Double] = []
        var design = StickerDesign()
        for i in 0...30 {
            design.choose(StickerMood.allCases[i%4])
            let start = DispatchTime.now().uptimeNanoseconds
            let file = try autoreleasepool { try design.render(nil) }
            let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
            XCTAssertGreaterThan(file.png.count, 3000)
            if i > 0 { times.append(ms) }
        }
        times.sort()
        print(String(format: "iOS sticker 512px n=30 P50=%.2fms P95=%.2fms", times[14], times[28]))
    }
}
