import Foundation
import UniformTypeIdentifiers
import CoreTransferable
import PhotosUI
import SwiftUI
import AVFoundation
import ImageIO

enum TripSpace {
    typealias Capacity = @Sendable (URL) -> Int64?
    static let available: Capacity = { directory in
        try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }
    static func check(bytes: Int, at directory: URL, using capacity: Capacity) throws {
        // Leave headroom for thumbnails and the SQLite transaction. A
        // filesystem that doesn't report a capacity still gets a normal write.
        if let free = capacity(directory), free < Int64(bytes) + 4_194_304 { throw TrailError.space }
    }
}

struct TripAsset: Identifiable, Equatable, Codable, Sendable {
    enum Kind: String, Codable, Sendable { case photo, movie }
    let id: UUID
    let kind: Kind
    let suffix: String
    let bytes: Int
    let seconds: Double?
    static func limit(_ kind: Kind) -> Int { kind == .photo ? 30 * 1_024 * 1_024 : 200 * 1_024 * 1_024 }
    var valid: Bool {
        guard (1...Self.limit(kind)).contains(bytes) else { return false }
        switch kind {
        case .photo:
            return ["heic","heif","jpeg","jpg","png","webp","gif","img"].contains(suffix) && seconds == nil
        case .movie:
            guard let seconds else { return false }
            return ["mov","mp4","m4v"].contains(suffix) && seconds > 0 && seconds.isFinite
        }
    }
    func url(in directory: URL) -> URL { directory.appending(path: "original." + suffix) }
    func thumbnail(in directory: URL) -> URL { directory.appending(path: "preview.jpg") }
    var length: String {
        guard let seconds, (0...86_400_000).contains(seconds) else { return "视频" }
        return String(format: "%d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }
}

struct ImportedAsset: Equatable, Sendable, Identifiable {
    let asset: TripAsset
    let directory: URL
    var id: UUID { asset.id }
    func discard() {
        guard directory.lastPathComponent == id.uuidString,
              directory.deletingLastPathComponent().standardizedFileURL.path == TripImport.staging.standardizedFileURL.path
        else { return }
        try? FileManager.default.removeItem(at: directory)
    }
}

// The provider owns the incoming URL only until FileRepresentation returns.
// Make a private, bounded file copy here. Never load a video into a Data value.
struct TripImport: Transferable, Sendable {
    static var staging: URL {
        URL.temporaryDirectory.appending(path: "FootprintImports", directoryHint: .isDirectory)
    }
    let id: UUID
    let directory: URL
    let url: URL
    let kind: TripAsset.Kind
    let bytes: Int

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { try own($0.file, as: .movie) }
        FileRepresentation(importedContentType: .image) { try own($0.file, as: .photo) }
    }

    static func own(_ source: URL, as kind: TripAsset.Kind, capacity: TripSpace.Capacity = TripSpace.available) throws -> Self {
        let properties = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true,
              let bytes = properties.fileSize, (1...TripAsset.limit(kind)).contains(bytes) else { throw TrailError.media }
        let id = UUID(), directory = staging.appending(path: id.uuidString, directoryHint: .isDirectory)
        let ext = source.pathExtension.lowercased()
        let suffix = kind == .movie ? (["mov","mp4","m4v"].contains(ext) ? ext : "mov") :
            (["heic","heif","jpeg","jpg","png","webp","gif"].contains(ext) ? ext : "img")
        let url = directory.appending(path: "original." + suffix)
        let file = FileManager.default
        do {
            try file.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
            try TripSpace.check(bytes: bytes, at: directory, using: capacity)
            try file.copyItem(at: source, to: url)
            try file.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
            guard try url.resourceValues(forKeys: [.fileSizeKey]).fileSize == bytes else { throw TrailError.media }
            return Self(id: id, directory: directory, url: url, kind: kind, bytes: bytes)
        } catch {
            try? file.removeItem(at: directory)
            throw error
        }
    }

    func prepare() async throws -> ImportedAsset {
        do {
            try Task.checkCancellation()
            let preview: CGImage
            var seconds: Double?
            switch kind {
            case .photo:
                guard let image = TripImages.read(url, pixels: 512) else { throw TrailError.media }
                preview = image
            case .movie:
                let movie = AVURLAsset(url: url)
                guard try await movie.load(.isPlayable) else { throw TrailError.media }
                let duration = try await movie.load(.duration).seconds
                guard duration > 0, duration.isFinite,
                      try await !movie.loadTracks(withMediaType: .video).isEmpty else { throw TrailError.media }
                seconds = duration
                let generator = AVAssetImageGenerator(asset: movie)
                generator.maximumSize = CGSize(width: 512, height: 512)
                generator.appliesPreferredTrackTransform = true
                preview = try await generator.image(at: .zero).image
            }
            try Task.checkCancellation()
            let asset = TripAsset(id: id, kind: kind, suffix: url.pathExtension, bytes: bytes, seconds: seconds)
            guard asset.valid, let dest = CGImageDestinationCreateWithURL(
                asset.thumbnail(in: directory) as CFURL, UTType.jpeg.identifier as CFString, 1, nil
            ) else { throw TrailError.media }
            CGImageDestinationAddImage(dest, preview, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
            guard CGImageDestinationFinalize(dest) else { throw TrailError.media }
            return ImportedAsset(asset: asset, directory: directory)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    static func load(_ selection: PhotosPickerItem) async throws -> ImportedAsset {
        guard let raw = try await selection.loadTransferable(type: TripImport.self) else { throw TrailError.media }
        return try await raw.prepare()
    }
}

enum TripImages {
    static func read(_ url: URL, pixels: Int) -> CGImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL,
            [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                      kCGImageSourceCreateThumbnailWithTransform: true,
                                      kCGImageSourceThumbnailMaxPixelSize: pixels,
                                      kCGImageSourceShouldCacheImmediately: true]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
    }

    static func purgeOldImports(now: Date = Date()) {
        let fm = FileManager.default
        let entries = try? fm.contentsOfDirectory(at: TripImport.staging, includingPropertiesForKeys: [.creationDateKey, .isSymbolicLinkKey])
        for entry in entries ?? [] where UUID(uuidString: entry.lastPathComponent) != nil {
            if let attributes = try? entry.resourceValues(forKeys: [.creationDateKey, .isSymbolicLinkKey]),
               let date = attributes.creationDate, attributes.isSymbolicLink != true, now.timeIntervalSince(date) > 86_400 {
                try? fm.removeItem(at: entry)
            }
        }
    }
}
