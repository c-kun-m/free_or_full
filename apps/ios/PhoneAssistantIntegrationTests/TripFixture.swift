// macOS-only test fixture generator, outside all iOS app targets.
#if os(macOS)
import AVFoundation
import Foundation

@main enum TripFixture {
    enum Issue: Error { case invalidPath, encoding, timeout(frame: Int), append(frame: Int) }
    static func main() async throws {
        guard CommandLine.arguments.count == 2 else { throw Issue.invalidPath }
        let url = URL(fileURLWithPath: CommandLine.arguments[1])
        guard !FileManager.default.fileExists(atPath: url.path) else { throw Issue.invalidPath }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let width = 480, height = 320
        let settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264,
                                       AVVideoWidthKey: width, AVVideoHeightKey: height]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? Issue.encoding }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(45))
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<60 {
            var result: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &result)
            guard let buffer = result else { throw Issue.encoding }
            CVPixelBufferLockBaseAddress(buffer, [])
            guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw Issue.encoding }
            for y in 0..<height {
                let row = base.advanced(by: CVPixelBufferGetBytesPerRow(buffer) * y).assumingMemoryBound(to: UInt32.self)
                row.update(repeating: y < 180 ? 0xffb8e6da : 0xff005c63, count: width)
                let mid = 60 + frame * 6
                for x in (mid-50)...(mid+50) where (x-mid)*(x-mid) + (y-110)*(y-110) < 2500 {
                    row[x] = 0xffffad52
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            let until = min(deadline, clock.now.advanced(by: .seconds(8)))
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? Issue.encoding }
                guard clock.now < until else { throw Issue.timeout(frame: frame) }
                try await Task.sleep(for: .milliseconds(8))
            }
            guard adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 15)) else {
                throw writer.error ?? Issue.append(frame: frame)
            }
        }
        input.markAsFinished()
        await withCheckedContinuation { c in writer.finishWriting { c.resume() } }
        guard writer.status == .completed else { throw writer.error ?? Issue.encoding }
    }
}
#endif
