import XCTest
import UIKit
import AVFoundation
@testable import PhoneAssistant

@MainActor
final class FootprintMediaTests: XCTestCase {
    private func workspace() throws -> URL {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }
    private func place() -> SavedSpot {
        SavedSpot(name: "Fixture", point: GeoPoint(31.1, 121.5), city: TrailCity("上海"), kind: .coffee)
    }

    private func image(_ root: URL) throws -> URL {
        let url = root.appending(path: "source.png")
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 76))
        try renderer.pngData { cg in
            UIColor.systemOrange.setFill()
            cg.fill(CGRect(x: 0, y: 0, width: 100, height: 76))
            UIColor.systemTeal.setFill()
            cg.fill(CGRect(x: 10, y: 10, width: 80, height: 56))
        }.write(to: url)
        return url
    }

    private enum FixtureFailure: Error {
        case start, encoderStopped(frame: Int), timeout(frame: Int), append(frame: Int), finish
    }

    private func movie(_ root: URL, fullHD: Bool = false) async throws -> URL {
        let file = root.appending(path: "source.mov")
        let writer = try AVAssetWriter(outputURL: file, fileType: .mov)
        let width = fullHD ? 1920 : 128, height = fullHD ? 1080 : 96
        let settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? FixtureFailure.start }
        defer { if writer.status == .writing { writer.cancelWriting() } }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(45))
        var longestWait = 0.0
        var slowestFrame = 0
        writer.startSession(atSourceTime: .zero)
        // A deterministic moving test pattern, generated before timing any import.
        var pattern = [UInt32]()
        if fullHD {
            var value: UInt32 = 17
            for _ in 0..<(width + 64) * 128 {
                value = value &* 1_664_525 &+ 1_013_904_223
                pattern.append(0xff000000 | (value >> 8))
            }
        }
        for frame in 0..<(fullHD ? 48 : 8) {
            var value: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &value)
            let buffer = try XCTUnwrap(value)
            CVPixelBufferLockBaseAddress(buffer, [])
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt32.self)
            let row = CVPixelBufferGetBytesPerRow(buffer) / 4
            if fullHD {
                pattern.withUnsafeBufferPointer { src in
                    guard let source = src.baseAddress else { return }
                    for y in 0..<height {
                        let offset = ((y + frame * 3) % 128) * (width + 64) + frame
                        base.advanced(by: y * row).update(from: source.advanced(by: offset), count: width)
                    }
                }
            } else {
                base.update(repeating: UInt32(0xff006060 + frame * 0x000f0f0f), count: row * height)
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            // The simulator can stall on the first full encoder queue. Give
            // every frame the remaining fixture budget, never a fresh timeout.
            // Import timings start only after the complete movie is available.
            let started = ProcessInfo.processInfo.systemUptime
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else { throw writer.error ?? FixtureFailure.encoderStopped(frame: frame) }
                guard clock.now < deadline else { throw FixtureFailure.timeout(frame: frame) }
                try await Task.sleep(for: .milliseconds(8))
            }
            guard clock.now < deadline else { throw FixtureFailure.timeout(frame: frame) }
            let wait = ProcessInfo.processInfo.systemUptime - started
            if wait > longestWait {
                longestWait = wait
                slowestFrame = frame
            }
            let time = CMTime(value: Int64(frame), timescale: fullHD ? 24 : 8)
            guard adaptor.append(buffer, withPresentationTime: time) else {
                throw writer.error ?? FixtureFailure.append(frame: frame)
            }
        }
        input.markAsFinished()
        await withCheckedContinuation { c in writer.finishWriting { c.resume() } }
        guard writer.status == .completed else { throw writer.error ?? FixtureFailure.finish }
        if fullHD {
            print(String(format: "TRAIL_FIXTURE maximum-encoder-wait=%.3f ms frame=%d", longestWait * 1_000, slowestFrame))
        }
        return file
    }

    func testFullHDImportAndCommitRoundTrips() async throws {
        let root = try workspace()
        let url = try await movie(root, fullHD: true)
        let video = AVURLAsset(url: url)
        let tracks = try await video.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let size = try await track.load(.naturalSize)
        let fps = try await track.load(.nominalFrameRate)
        XCTAssertEqual(size, CGSize(width: 1920, height: 1080))
        XCTAssertEqual(fps, 24, accuracy: 0.1)
        let db = FootprintStore(root: root)
        let spot = try await db.saveSpot(place())
        var staging = [Double](), commit = [Double]()
        let bytes = try XCTUnwrap(url.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        for _ in 0..<20 {
            let start = ProcessInfo.processInfo.systemUptime
            let file = try await TripImport.own(url, as: .movie).prepare()
            defer { file.discard() }
            let prepared = ProcessInfo.processInfo.systemUptime
            let visit = TravelNote(spotID: spot.id, text: "1080p", assets: [file.asset])
            let saved = try await db.saveNote(visit, importing: [file])
            let written = ProcessInfo.processInfo.systemUptime
            staging.append(1000 * (prepared - start))
            commit.append(1000 * (written - prepared))
            let directory = db.directory(file.id)
            let original = file.asset.url(in: directory)
            XCTAssertEqual(try original.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes)
            let preview = try XCTUnwrap(TripImages.read(file.asset.thumbnail(in: directory), pixels: 1024))
            XCTAssertLessThanOrEqual(max(preview.width,preview.height), 512)
            XCTAssertEqual(file.asset.seconds ?? 0, 2, accuracy: 0.1)
            try await db.remove(note: saved)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        }
        let empty = try await db.snapshot()
        XCTAssertEqual(empty.mediaCount, 0)
        XCTAssertEqual(empty.spots.first?.visits, 0)
        await db.close()
        for (name,samples) in [("stage+preview",staging),("files+SQL",commit)] {
            let s = samples.sorted()
            print(String(format: "TRAIL_IMPORT %@ 1920x1080 H.264 bytes=%d n=%d P50=%.3f P95=%.3f max=%.3f ms",
                         name, bytes, s.count, s[9], s[18], s[19]))
        }
    }

    func testMoviePhotoAndTextStillReadableAfterDeletingSourceAndRelaunching() async throws {
        let root = try workspace()
        let db = FootprintStore(root: root)
        let url = try await movie(root)
        let img = try image(root)
        let clip = try await TripImport.own(url, as: .movie).prepare()
        let pic = try await TripImport.own(img, as: .photo).prepare()
        defer { pic.discard(); clip.discard() }
        let item = place()
        let note = TravelNote(spotID: item.id, visited: true, text: "下次试一杯拿铁", assets: [pic.asset,clip.asset])
        try await db.saveSpot(item, note: note, importing: [pic,clip])
        try FileManager.default.removeItem(at: img)
        try FileManager.default.removeItem(at: url)
        await db.close()
        let relaunch = FootprintStore(root: root)
        let notes = try await relaunch.notes(at: item.id)
        let reopened = try XCTUnwrap(notes.first)
        XCTAssertEqual(reopened.text, note.text)
        XCTAssertEqual(reopened.assets.map(\.kind), [.photo,.movie])
        let stored = try await relaunch.snapshot()
        XCTAssertEqual(stored.mediaCount, 2)
        let picture = pic.asset.url(in: relaunch.directory(pic.id))
        XCTAssertNotNil(TripImages.read(picture, pixels: 1200))
        let asset = AVURLAsset(url: clip.asset.url(in: relaunch.directory(clip.id)))
        let playable = try await asset.load(.isPlayable)
        XCTAssertTrue(playable)
        let duration = try await asset.load(.duration).seconds
        XCTAssertGreaterThan(duration, 0.5)
        for file in [clip,pic] {
            XCTAssertNotNil(TripImages.read(file.asset.thumbnail(in: db.directory(file.id)), pixels: 150))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.directory.path))
        }
    }

    func testInvalidFileDoesNotLeaveStagingArea() async throws {
        let root = try workspace()
        for kind in [TripAsset.Kind.photo, .movie] {
            let url = root.appending(path: "broken")
            try Data("not a photo or video".utf8).write(to: url)
            let raw = try TripImport.own(url, as: kind)
            do { _ = try await raw.prepare(); XCTFail("accepted damaged media") } catch {}
            XCTAssertFalse(FileManager.default.fileExists(atPath: raw.directory.path))
        }
    }

    func testEmptyOversizeAndLinkedFileAreRejectedBeforeCopy() throws {
        let root = try workspace()
        let url = root.appending(path: "blank.png")
        try Data().write(to: url)
        XCTAssertThrowsError(try TripImport.own(url, as: .photo))
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: UInt64(TripAsset.limit(.movie) + 1))
        try file.close()
        XCTAssertThrowsError(try TripImport.own(url, as: .movie))
        XCTAssertThrowsError(try TripImport.own(url, as: .photo))
        let link = root.appending(path: "alias.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: image(root))
        XCTAssertThrowsError(try TripImport.own(link, as: .photo))
    }

    func testCancelledDraftLeavesOriginalAlone() async throws {
        let root = try workspace()
        let url = try image(root)
        let pic = try await TripImport.own(url, as: .photo).prepare()
        pic.discard()
        XCTAssertFalse(FileManager.default.fileExists(atPath: pic.directory.path))
        XCTAssertNotNil(TripImages.read(url, pixels: 512))
    }

    func testLowSpaceAfterStagingKeepsExistingNoteAndRetriableCopy() async throws {
        let root = try workspace(), item = place()
        let url = try image(root)
        XCTAssertThrowsError(try TripImport.own(url, as: .photo, capacity: { _ in 0 })) {
            XCTAssertEqual($0 as? TrailError, .space)
        }
        let stored = FootprintStore(root: root, capacity: { _ in 100 })
        try await stored.saveSpot(item, note: TravelNote(spotID: item.id, text: "原记录"))
        let first = try await stored.notes(at: item.id)
        var draft = try XCTUnwrap(first.first)
        let picture = try await TripImport.own(url, as: .photo).prepare()
        defer { picture.discard() }
        draft.text = "修改后"
        draft.assets = [picture.asset]
        do {
            try await stored.saveNote(draft, importing: [picture])
            XCTFail("accepted an import without available space")
        } catch { XCTAssertEqual(error as? TrailError, .space) }
        let after = try await stored.notes(at: item.id)
        XCTAssertEqual(after, first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: picture.directory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stored.directory(picture.id).path))
        await stored.close()
        let retry = FootprintStore(root: root)
        try await retry.saveNote(draft, importing: [picture])
        let updated = try await retry.notes(at: item.id)
        XCTAssertEqual(updated.first?.assets, draft.assets)
        XCTAssertEqual(updated.first?.text, "修改后")
        XCTAssertNotNil(TripImages.read(url, pixels: 512))
        await retry.close()
    }

    func testTransactionRollsBackIfImportInterrupted() async throws {
        let root = try workspace(), item = place()
        let db = FootprintStore(root: root)
        let source = try image(root)
        let first = try await TripImport.own(source, as: .photo).prepare()
        let second = try await TripImport.own(source, as: .photo).prepare()
        defer { first.discard(); second.discard() }
        let note = TravelNote(spotID: item.id, assets: [first.asset,second.asset])
        try FileManager.default.removeItem(at: second.asset.url(in: second.directory))
        do { try await db.saveSpot(item, note: note, importing: [first,second]); XCTFail("partial save") } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.directory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: db.directory(first.id).path))
        let view = try await db.snapshot()
        XCTAssertTrue(view.spots.isEmpty && view.cities.isEmpty)
    }

    func testRemovingOnePhotoAndWholeSpotDoesNotRemoveAlbums() async throws {
        let root = try workspace(), item = place()
        let db = FootprintStore(root: root)
        let source = try image(root)
        let first = try await TripImport.own(source, as: .photo).prepare()
        let second = try await TripImport.own(source, as: .photo).prepare()
        defer { first.discard(); second.discard() }
        let note = TravelNote(spotID: item.id, assets: [first.asset,second.asset])
        let saved = try await db.saveSpot(item, note: note, importing: [first,second])
        let rows = try await db.notes(at: item.id)
        var n = try XCTUnwrap(rows.first)
        n.assets.removeFirst()
        try await db.saveNote(n)
        XCTAssertFalse(FileManager.default.fileExists(atPath: db.directory(first.id).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: db.directory(second.id).path))
        try await db.remove(spot: saved)
        XCTAssertFalse(FileManager.default.fileExists(atPath: db.directory(second.id).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testOrphanCleanupKeepsCommittedMediaAfterCrash() async throws {
        let root = try workspace(), item = place()
        let db = FootprintStore(root: root)
        let pic = try await TripImport.own(image(root), as: .photo).prepare()
        defer { pic.discard() }
        try await db.saveSpot(item, note: TravelNote(spotID: item.id, assets: [pic.asset]), importing: [pic])
        let interrupted = db.directory(UUID())
        try FileManager.default.createDirectory(at: interrupted, withIntermediateDirectories: true)
        await db.close()
        _ = try await db.snapshot()
        XCTAssertFalse(FileManager.default.fileExists(atPath: interrupted.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: db.directory(pic.id).path))
    }

    func testCannotAttachUnownedOrDuplicateMedia() async throws {
        let root = try workspace(), item = place()
        let db = FootprintStore(root: root)
        let pic = try await TripImport.own(image(root), as: .photo).prepare()
        defer { pic.discard() }
        let duplicate = TravelNote(spotID: item.id, assets: [pic.asset,pic.asset])
        XCTAssertFalse(duplicate.valid)
        do {
            try await db.saveSpot(item, note: TravelNote(spotID: item.id, assets: [pic.asset]))
            XCTFail("asset must be owned")
        } catch { XCTAssertEqual(error as? TrailError, .media) }
        XCTAssertFalse(TripAsset(id: UUID(), kind: .movie, suffix: "../mov", bytes: 1, seconds: 1).valid)
    }
}
