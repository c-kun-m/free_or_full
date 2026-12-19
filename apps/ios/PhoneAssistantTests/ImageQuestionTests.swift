import XCTest
import UIKit
import ImageIO
import UniformTypeIdentifiers
@testable import PhoneAssistant

@MainActor
final class ImageQuestionTests: XCTestCase {
    func testQuestionStripsMetadataResizesAndRejectsUnreadableImages() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let source = UIGraphicsImageRenderer(size: CGSize(width: 2560, height: 1440), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 1280, height: 1440))
            UIColor.blue.setFill()
            context.fill(CGRect(x: 1280, y: 0, width: 1280, height: 1440))
        }
        let file = NSMutableData()
        let encoder = try XCTUnwrap(CGImageDestinationCreateWithData(file, UTType.jpeg.identifier as CFString, 1, nil))
        let tag = "PRIVATE_TAG_TEST"
        let properties: [CFString: Any] = [
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: tag],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 26.0, kCGImagePropertyGPSLatitudeRef: "N"]
        ]
        CGImageDestinationAddImage(encoder, try XCTUnwrap(source.cgImage), properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(encoder))
        XCTAssertNotNil((file as Data).range(of: Data(tag.utf8)))
        let photo = ChosenPhoto(data: file as Data)
        var times: [Double] = []
        for n in 0...30 {
            let start = DispatchTime.now().uptimeNanoseconds
            let data = try await PicturePipeline.shared.prepareQuestion(photo)
            if n > 0 { times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6) }
            XCTAssertLessThanOrEqual(data.count, ImageChatUpload.maxBytes)
            XCTAssertNil(data.range(of: Data(tag.utf8)))
            let decoded = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
            let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(decoded, 0, nil) as? [CFString: Any])
            XCTAssertNil(props[kCGImagePropertyGPSDictionary])
            XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, 1440)
            XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, 810)
            XCTAssertNotNil(UIImage(data: data))
        }
        times.sort()
        print(String(format: "iOS photo prepare 2560x1440 n=30 P50=%.3fms P95=%.3fms", times[14], times[28]))
        do {
            _ = try await PicturePipeline.shared.prepareQuestion(ChosenPhoto(data: Data([0, 1])))
            XCTFail("Damaged photo accepted")
        } catch { XCTAssertTrue(error is PhotoProblem) }
    }
}
