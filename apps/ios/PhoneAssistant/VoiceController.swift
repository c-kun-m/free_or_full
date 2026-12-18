import Foundation
import Combine
import Accelerate
@preconcurrency import AVFoundation
@preconcurrency import Speech

// The audio tap and recognition callback do not touch MainActor state.
private final class RecognitionSink: @unchecked Sendable {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private let detectSpeech: Bool
    private var lastSound: ContinuousClock.Instant?

    init(_ request: SFSpeechAudioBufferRecognitionRequest, detectSpeech: Bool) {
        self.request = request
        self.detectSpeech = detectSpeech
    }
    func append(_ buffer: AVAudioPCMBuffer) {
        var rms: Float = 0
        if detectSpeech, buffer.frameLength > 0, let data = buffer.floatChannelData {
            vDSP_rmsqv(data[0], 1, &rms, vDSP_Length(buffer.frameLength))
        }
        lock.lock(); defer { lock.unlock() }
        if rms >= 0.006 { lastSound = .now }
        request?.append(buffer)
    }
    func heardSound() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let lastSound else { return false }
        return lastSound.duration(to: .now) < .seconds(2)
    }
    func end() {
        lock.lock(); defer { lock.unlock() }
        request?.endAudio(); request = nil
    }
}

@MainActor
final class VoiceController: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    @Published private(set) var captured: CapturedWords?
    @Published private(set) var wakeReady: CapturedWords?
    @Published private(set) var wakeArmed = false
    @Published private(set) var wakePreview: String?
    private var wake = WakeWindow()
    private var silence: Task<Void, Never>?
    @Published private(set) var isRecording = false
    @Published private(set) var isStarting = false
    @Published private(set) var isSpeaking = false
    @Published private(set) var monitoring = false
    @Published private(set) var bargeCount = 0
    @Published private(set) var audioInterrupted = 0
    @Published var error: String?
    @Published private(set) var notice: String?
    private var engine = AVAudioEngine()
    private var synthesizer = AVSpeechSynthesizer()
    private var recognition: SFSpeechRecognitionTask?
    private var sink: RecognitionSink?
    private var hasTap = false
    private var generation = 0
    private var limit: Task<Void, Never>?
    private var utteranceID: ObjectIdentifier?
    private var flow = SpeechFlow()
    private(set) var automatic = false
    private var gate = InterruptionGate()
    private var monitorUntil: ContinuousClock.Instant?
    private var usedAudio = false
    private var monitorFailure = false

    override init() {
        super.init()
        synthesizer.delegate = self
        let center = NotificationCenter.default
        for name in [AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification,
                     AVAudioSession.mediaServicesWereResetNotification] {
            center.addObserver(self, selector: #selector(audioEvent(_:)), name: name, object: nil)
        }
    }
    @objc nonisolated private func audioEvent(_ note: Notification) {
        if note.name == AVAudioSession.routeChangeNotification {
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  AVAudioSession.RouteChangeReason(rawValue: raw) == .oldDeviceUnavailable else { return }
        }
        if note.name == AVAudioSession.interruptionNotification {
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
        }
        let reset = note.name == AVAudioSession.mediaServicesWereResetNotification
        Task { @MainActor [weak self] in
            guard let self else { return }
            let engaged = self.isRecording || self.isStarting || self.isSpeaking
            self.stop()
            self.audioInterrupted += 1
            if engaged { self.notice = "音频已中断。输入的文字会保留，可手动重新录音或朗读。" }
            if reset {
                self.engine = AVAudioEngine()
                self.synthesizer = AVSpeechSynthesizer()
                self.synthesizer.delegate = self
            }
        }
    }

    func start(wakeWord: Bool = false, localOnly: Bool = true) async {
        stop()
        resetPlaybackOptions()
        wakeArmed = wakeWord
        await listen(overPlayback: false, localOnly: localOnly || wakeWord)
    }
    private func listen(overPlayback: Bool, localOnly: Bool = true) async {
        let expected = generation
        isStarting = true
        let microphone = await AVAudioApplication.requestRecordPermission()
        guard generation == expected else { return }
        guard microphone else { failedCapture("未允许使用麦克风，请在系统设置中开启。"); return }
        let authorized: Bool = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in continuation.resume(returning: status == .authorized) }
        }
        guard generation == expected else { return }
        guard authorized else { failedCapture("未允许使用语音识别，请在系统设置中开启。"); return }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")), recognizer.isAvailable else {
            failedCapture("语音识别暂不可用。"); return
        }
        guard !localOnly || recognizer.supportsOnDeviceRecognition else {
            failedCapture("本机暂不支持中文离线识别。"); return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            if overPlayback {
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
            } else {
                try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            }
            try session.setActive(true)
            usedAudio = true
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.requiresOnDeviceRecognition = localOnly || recognizer.supportsOnDeviceRecognition
            if wakeArmed { request.contextualStrings = ["小管家", "查账", "提醒我", "今天花了多少钱"] }
            let sink = RecognitionSink(request, detectSpeech: overPlayback)
            self.sink = sink
            let input = engine.inputNode
            if overPlayback { try input.setVoiceProcessingEnabled(true) }
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw ClientError.message("麦克风不可用。") }
            recognition = recognizer.recognitionTask(with: request) { @Sendable [weak self] result, failure in
                let text = result?.bestTranscription.formattedString
                let finished = result?.isFinal == true
                let failed = failure != nil
                Task { @MainActor [weak self] in
                    guard let self, self.generation == expected else { return }
                    if self.wakeArmed {
                        if let text { self.updateWake(text, session: expected) }
                        if failed { self.failedCapture("唤醒识别已停止。") }
                        else if finished { self.finishWake(session: expected) }
                        return
                    }
                    if let text {
                        var words: String? = text
                        if overPlayback {
                            words = self.gate.receive(text, final: finished, audible: sink.heardSound())
                            if words != nil && self.monitoring {
                                // Keep the mic tap in place for the user's next words.
                                self.monitoring = false
                                self.flow.interrupt()
                                self.endPlayback()
                                self.bargeCount += 1
                            }
                        }
                        if let words, !words.isEmpty { self.captured = CapturedWords(session: expected, text: words) }
                    }
                    if finished || failed {
                        if failed && self.captured?.session != expected && !self.gate.interrupted {
                            self.failedCapture("未能识别语音。")
                        } else { self.stopRecording() }
                    }
                }
            }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable buffer, _ in sink.append(buffer) }
            hasTap = true
            engine.prepare()
            try engine.start()
            isStarting = false
            isRecording = true
            let deadline = overPlayback ? monitorUntil ?? .now : .now.advanced(by: .seconds(45))
            limit = Task { [weak self] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                guard !Task.isCancelled, let self, self.generation == expected else { return }
                if self.wakeArmed { self.finishWake(session: expected); return }
                if self.monitoring { self.notice = "语音插话已到时，可点麦克风打断。" }
                self.stopRecording()
            }
        } catch { failedCapture(error.localizedDescription) }
    }
    private func updateWake(_ text: String, session: Int) {
        let candidate = wake.receive(text)
        guard wakePreview != candidate else { return }
        wakePreview = candidate
        silence?.cancel()
        guard let candidate, !candidate.isEmpty else { return }
        silence = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(1700)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.finishWake(session: session)
        }
    }
    private func finishWake(session: Int) {
        guard generation == session, wakeArmed else { return }
        let text = wakePreview
        stopRecording()
        guard let text, !text.isEmpty else {
            notice = "这次没有听到「小管家」和完整问题，麦克风已关闭。"
            return
        }
        notice = "已结束本次唤醒，麦克风已关闭。"
        wakeReady = CapturedWords(session: session, text: text)
    }
    private func failedCapture(_ message: String) {
        if monitoring {
            notice = message + "本次可点麦克风打断。"
            monitorFailure = true
        } else { error = message + "你仍可以输入文字。" }
        stopRecording()
    }
    private func deactivateIfIdle() {
        if usedAudio && !isRecording && !isSpeaking && !isStarting {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            usedAudio = false
        }
    }
    func finishInputManually() {
        if wakeArmed, let text = wakePreview, !text.isEmpty {
            captured = CapturedWords(session: generation, text: text)
        }
        stopRecording()
    }
    func stopRecording() {
        generation += 1
        isStarting = false
        limit?.cancel(); limit = nil
        silence?.cancel(); silence = nil
        wakeArmed = false
        wakePreview = nil
        wake = WakeWindow()
        if hasTap || engine.isRunning {
            engine.stop()
            if hasTap { engine.inputNode.removeTap(onBus: 0); hasTap = false }
        }
        sink?.end(); sink = nil
        recognition?.cancel(); recognition = nil
        if isRecording || monitoring { engine = AVAudioEngine() }
        monitoring = false
        isRecording = false
        deactivateIfIdle()
    }

    func receive(_ update: SpeechUpdate, allowBarge: Bool) {
        if flow.id != update.id { stop(); resetPlaybackOptions() }
        automatic = true
        switch flow.consume(update) {
        case .wait: break
        case .stop: stop()
        case .say(let phrase): enqueue(phrase, allowBarge: allowBarge)
        }
    }
    func speak(_ text: String, allowBarge: Bool = false) {
        stop()
        resetPlaybackOptions()
        enqueue(String(text.prefix(4000)), allowBarge: allowBarge)
    }
    private func resetPlaybackOptions() {
        automatic = false
        gate = InterruptionGate()
        monitorFailure = false
        monitorUntil = nil
        notice = nil
    }
    private func enqueue(_ text: String, allowBarge: Bool) {
        guard !text.isEmpty else { return }
        do {
            let first = !isSpeaking
            if first {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playback, mode: .spokenAudio, options: .duckOthers)
                try session.setActive(true)
                usedAudio = true
            }
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = AVSpeechSynthesisVoice(language: "zh-CN")
            utteranceID = ObjectIdentifier(utterance)
            isSpeaking = true
            gate.playback(text)
            synthesizer.speak(utterance)
            if allowBarge && first && !monitorFailure {
                let until = monitorUntil ?? .now.advanced(by: .seconds(45))
                monitorUntil = until
                guard until > .now else { return }
                monitoring = true
                isStarting = true
                let expected = generation
                Task { [weak self] in
                    guard let self, self.generation == expected && self.isSpeaking else { return }
                    await self.listen(overPlayback: true)
                }
            }
        } catch { stop(); self.error = error.localizedDescription }
    }
    private func endPlayback() {
        utteranceID = nil
        synthesizer.stopSpeaking(at: .immediate)
        isSpeaking = false
        deactivateIfIdle()
    }
    func stopSpeaking() {
        flow.interrupt()
        if monitoring { stopRecording() }
        endPlayback()
    }
    func stop() { stopRecording(); stopSpeaking() }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in
            guard let self, self.utteranceID == id else { return }
            self.utteranceID = nil
            self.isSpeaking = false
            if self.monitoring { self.stopRecording() }
            self.deactivateIfIdle()
        }
    }
}
