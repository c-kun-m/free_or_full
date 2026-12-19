import Foundation
@preconcurrency import AVFoundation

// AVSpeechSynthesizer writes buffers on a system queue. The writer owns the
// file and continuation under one lock, including when cancellation or a
// deadline races the final empty buffer.
final class SpeechFileWriter: @unchecked Sendable {
    private let path: URL
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var finished = false
    private var seconds: TimeInterval = 0
    private var waiting: CheckedContinuation<Void, Error>?

    init(path: URL) { self.path = path }

    func start(_ continuation: CheckedContinuation<Void, Error>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !finished && waiting == nil else {
            continuation.resume(throwing: AlertIssue.noSound)
            return false
        }
        waiting = continuation
        return true
    }

    func abort() {
        lock.lock()
        defer { lock.unlock() }
        end(success: false)
    }

    private func end(success: Bool) {
        guard !finished else { return }
        finished = true
        file = nil
        if success { waiting?.resume() }
        else { waiting?.resume(throwing: AlertIssue.noSound) }
        waiting = nil
    }

    func append(_ buffer: AVAudioBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        guard let pcm = buffer as? AVAudioPCMBuffer else { end(success: false); return }
        if pcm.frameLength == 0 { end(success: seconds > 0.08); return }
        guard pcm.format.sampleRate > 0 && (1...2).contains(pcm.format.channelCount) else { end(success: false); return }
        seconds += Double(pcm.frameLength) / pcm.format.sampleRate
        guard seconds.isFinite, seconds < 28 else { end(success: false); return }
        do {
            if file == nil {
                let settings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: pcm.format.sampleRate,
                    AVNumberOfChannelsKey: Int(pcm.format.channelCount), AVLinearPCMBitDepthKey: 16,
                    AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                    AVLinearPCMIsNonInterleaved: false
                ]
                file = try AVAudioFile(forWriting: path, settings: settings,
                    commonFormat: pcm.format.commonFormat, interleaved: pcm.format.isInterleaved)
            }
            try file?.write(from: pcm)
        } catch { end(success: false) }
    }
}

@MainActor
enum SpokenSound {
    private static var dir: URL { URL.libraryDirectory.appending(path: "Sounds", directoryHint: .isDirectory) }
    nonisolated static func filename(_ ticket: UUID) -> String { "pa-speech-" + ticket.uuidString + ".caf" }
    private static func url(_ ticket: UUID) -> URL { dir.appending(path: filename(ticket)) }

    static func render(_ item: AgendaItem) async throws -> String {
        guard item.spoken && !item.hideDetail && item.valid, let voice = AVSpeechSynthesisVoice(language: "zh-CN") else {
            throw AlertIssue.noSound
        }
        let synth = AVSpeechSynthesizer()
        let speech = AVSpeechUtterance(string: "时间到了。\(item.title)。")
        speech.voice = voice
        let fm = FileManager.default
        var path = url(item.ticket)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let writer = SpeechFileWriter(path: path)
        let timeout = Task {
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled { writer.abort() }
        }
        defer { timeout.cancel() }
        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    guard writer.start(continuation) else { return }
                    synth.write(speech) { @Sendable buffer in writer.append(buffer) }
                }
            } onCancel: { writer.abort() }
            try Task.checkCancellation()
            let reader = try AVAudioFile(forReading: path)
            guard reader.length > 0 && Double(reader.length) / reader.fileFormat.sampleRate < 29 else { throw AlertIssue.noSound }
            // The OS can play this while locked after the first unlock.
            try fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: path.path)
            var info = URLResourceValues()
            info.isExcludedFromBackup = true
            try path.setResourceValues(info)
            return path.lastPathComponent
        } catch {
            synth.stopSpeaking(at: .immediate)
            discard(item.ticket)
            throw AlertIssue.noSound
        }
    }

    static func discard(_ ticket: UUID) { try? FileManager.default.removeItem(at: url(ticket)) }

    static func clean(keeping tickets: Set<UUID>) {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "caf" {
            let name = file.deletingPathExtension().lastPathComponent
            guard name.hasPrefix("pa-speech-"), let ticket = UUID(uuidString: String(name.dropFirst(10))),
                  !tickets.contains(ticket), file.lastPathComponent == url(ticket).lastPathComponent else { continue }
            discard(ticket)
        }
    }
}
