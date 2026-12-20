// Only copied into a temporary hosted simulator test. The photo source files
// are generated in another process. No pairing, network or Photos permission.
#if targetEnvironment(simulator)
import Darwin
import ImageIO
import XCTest
@testable import PhoneAssistant

private func footprint() -> Int {
    var info = task_vm_info_data_t()
    let words = MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
    var count = mach_msg_type_number_t(words)
    let result = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: integer_t.self, capacity: words) { raw in
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), raw, &count)
        }
    }
    return result == KERN_SUCCESS ? Int(info.phys_footprint) : 0
}

final class PhotoLoadTests: XCTestCase {
    private struct Measurement: Encodable {
        let mp, iteration, fileBytes, jpegBytes, width, height, preparationUs: Int
        let before, withInput, sampledMax, after, readings: Int
    }

    private func one(_ mp: Int, _ iteration: Int) async throws -> Measurement {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "photo-\(mp)", withExtension: "jpg"))
        let before = footprint()
        let original = try Data(contentsOf: url)
        let tag = Data("SYNTHETIC_LOAD_TAG".utf8)
        XCTAssertNotNil(original.range(of: tag))
        XCTAssertLessThanOrEqual(original.count, ChosenPhoto.maximum)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(original as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, mp == 12 ? 4032 : 8064)
        XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, mp == 12 ? 3024 : 6048)
        XCTAssertEqual(properties[kCGImagePropertyOrientation] as? Int, mp == 12 ? 1 : 6)
        let withInput = footprint()
        let monitor = Task.detached(priority: .utility) {
            var samples: [Int] = []
            while !Task.isCancelled {
                samples.append(footprint())
                try? await Task.sleep(for: .milliseconds(2))
            }
            return samples
        }
        defer { monitor.cancel() }
        let start = DispatchTime.now().uptimeNanoseconds
        let prepared = try await PicturePipeline.shared.prepareQuestion(ChosenPhoto(data: original))
        let duration = Int((DispatchTime.now().uptimeNanoseconds - start) / 1000)
        monitor.cancel()
        let after = footprint()
        let samples = await monitor.value + [before, withInput, after]
        XCTAssertGreaterThan(samples.count, 3)
        XCTAssertGreaterThan(try XCTUnwrap(samples.min()), 0)
        XCTAssertLessThanOrEqual(prepared.count, ImageChatUpload.maxBytes)
        XCTAssertNil(prepared.range(of: tag))
        let decoded = try XCTUnwrap(CGImageSourceCreateWithData(prepared as CFData, nil))
        let meta = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(decoded, 0, nil) as? [CFString: Any])
        let width = try XCTUnwrap(meta[kCGImagePropertyPixelWidth] as? Int)
        let height = try XCTUnwrap(meta[kCGImagePropertyPixelHeight] as? Int)
        XCTAssertEqual(width, mp == 12 ? 1440 : 1080)
        XCTAssertEqual(height, mp == 12 ? 1080 : 1440)
        XCTAssertNil(meta[kCGImagePropertyGPSDictionary])
        return .init(mp: mp, iteration: iteration, fileBytes: original.count, jpegBytes: prepared.count,
                     width: width, height: height, preparationUs: duration, before: before, withInput: withInput,
                     sampledMax: samples.max() ?? 0, after: after, readings: samples.count)
    }

    func testFullResolutionInputs() async throws {
        continueAfterFailure = false
        var count = 0
        for iteration in 0...30 {
            for mp in (iteration.isMultiple(of: 2) ? [12,48] : [48,12]) {
                let result = try await one(mp, iteration)
                let bytes = try JSONEncoder().encode(result)
                print("PA_PHOTO_LOAD " + String(decoding: bytes, as: UTF8.self))
                count += 1
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(count, 62)
        print("PA_PHOTO_SETTLED \(footprint())")
    }
}
#endif
