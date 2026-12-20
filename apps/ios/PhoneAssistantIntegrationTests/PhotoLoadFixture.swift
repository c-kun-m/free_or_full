// Build with swiftc on the test Mac. This process exits before the simulator
// starts profiling, so the original full-size raster is never in the app.
#if os(macOS)
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@main
enum PhotoLoadFixture {
    static func main() throws {
        precondition(CommandLine.arguments.count == 2)
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        for scale in 1...2 {
            try autoreleasepool {
                try create(root, scale: scale)
            }
        }
    }

    static func create(_ root: URL, scale: Int) throws {
        let w = 4032 * scale, h = 3024 * scale
        let file = root.appendingPathComponent(scale == 1 ? "photo-12.jpg" : "photo-48.jpg")
        guard !FileManager.default.fileExists(atPath: file.path),
              let canvas = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8,
                                     bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let data = canvas.data?.assumingMemoryBound(to: UInt8.self)
        else { throw CocoaError(.fileWriteUnknown) }
        // Bounded high-frequency detail plus gradients. No photo library or files as inputs.
        var seed: UInt32 = 17
        for y in 0..<h {
            for x in 0..<w {
                seed = seed &* 1664525 &+ 1013904223
                let n = Int(seed >> 27)
                let offset = (y * w + x) * 4
                data[offset] = UInt8(n + ((x / 3 + y / 5) % 220))
                data[offset+1] = UInt8(n + ((x / 7 + y / 3) % 210))
                data[offset+2] = UInt8(n + (x / 24 + y / 32) % 2 * 175)
                data[offset+3] = 255
            }
        }
        guard let raster = canvas.makeImage(),
              let output = CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.60,
            kCGImagePropertyOrientation: scale == 1 ? 1 : 6,
            kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFArtist: "SYNTHETIC_LOAD_TAG"]
        ]
        CGImageDestinationAddImage(output, raster, properties as CFDictionary)
        guard CGImageDestinationFinalize(output) else { throw CocoaError(.fileWriteUnknown) }
    }
}
#endif
