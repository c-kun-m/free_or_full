import AVFAudio
import XCTest
@testable import PhoneAssistant

final class SpeechFlowTests: XCTestCase {
    private func update(_ version: Int, _ text: String, _ status: String = "running", id: String = "one") -> SpeechUpdate {
        SpeechUpdate(id: id, status: status, version: version, text: text)
    }
    func testOnlyCommittedSentencesSpokenOnceInOrder() {
        var flow = SpeechFlow()
        XCTAssertEqual(flow.consume(update(1, "我在")), .wait)
        XCTAssertEqual(flow.consume(update(2, "我在。还没")), .say("我在。"))
        XCTAssertEqual(flow.consume(update(2, "我在。还没！")), .wait)
        XCTAssertEqual(flow.consume(update(1, "过期")), .wait)
        XCTAssertEqual(flow.consume(update(4, "我在。还没结束！再等一下")), .say("还没结束！"))
        XCTAssertEqual(flow.consume(update(5, "我在。还没结束！再等一下", "succeeded")), .say("再等一下"))
        XCTAssertEqual(flow.consume(update(6, "晚到。")), .wait)
        XCTAssertEqual(flow.consume(update(1, "另一次回答。", id: "new")), .say("另一次回答。"))
        XCTAssertEqual(flow.consume(update(2, "被改写。", id: "new")), .stop)
    }
    func testCancelTimeoutAndSizeBound() {
        var flow = SpeechFlow()
        XCTAssertEqual(flow.consume(update(1, "未读", "cancelled")), .stop)
        XCTAssertEqual(flow.consume(update(2, "过期。")), .wait)
        XCTAssertEqual(flow.consume(update(1, "未读", "failed", id: "failed")), .stop)
        let text = String(repeating: "🍎", count: 5500)
        XCTAssertEqual(flow.consume(update(1, text, id: "long")), .say(String(text.prefix(2400))))
        XCTAssertEqual(flow.consume(update(2, text, "succeeded", id: "long")), .wait)
    }
    func testRepeatedInterruptionDoesNotRestart() {
        var flow = SpeechFlow()
        for index in 0..<1000 {
            let id = String(index)
            XCTAssertEqual(flow.consume(update(1, "第一句。", id: id)), .say("第一句。"))
            flow.interrupt()
            XCTAssertEqual(flow.consume(update(2, "第一句。后续。", "succeeded", id: id)), .wait)
        }
    }
    func testVoiceGateRejectsEchoNoiseAndSingleTransient() {
        var gate = InterruptionGate()
        gate.playback("我刚才说的是「停一下」。一会儿出门。")
        XCTAssertNil(gate.receive("停一下", final: false, audible: true))
        XCTAssertNil(gate.receive("一会儿出门", final: true, audible: true))
        XCTAssertNil(gate.receive("你在吗", final: true, audible: false))
        XCTAssertNil(gate.receive("什么地点", final: false, audible: true))
        XCTAssertNil(gate.receive("明天几点", final: false, audible: true))
        XCTAssertFalse(gate.interrupted)
        XCTAssertEqual(gate.receive("明天几点开会？", final: false, audible: true), "明天几点开会？")
        XCTAssertTrue(gate.interrupted)
    }
    func testEchoPrefixBeforeCommandDoesNotEnterDraft() {
        var gate = InterruptionGate()
        gate.playback("下周一和周二，请记得出门。")
        XCTAssertNil(gate.receive("请记得出门", final: false, audible: true))
        XCTAssertEqual(gate.receive("请记得出门。停一下", final: false, audible: true), "")
        XCTAssertEqual(gate.receive("请记得出门。停一下，改到周三。", final: true, audible: false), "改到周三。")
    }
    @MainActor func testCallAndUnplugSuppressLatePlaybackWithoutAutoResume() async throws {
        let voice = VoiceController()
        for (name, info) in [
            (AVAudioSession.interruptionNotification, [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]),
            (AVAudioSession.routeChangeNotification, [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue])
        ] {
            let id = UUID().uuidString
            voice.receive(update(1, "这是一个测试回答，耳机拔出或接到电话需要停下。", id: id), allowBarge: false)
            XCTAssertTrue(voice.isSpeaking)
            let before = voice.audioInterrupted
            NotificationCenter.default.post(name: name, object: AVAudioSession.sharedInstance(), userInfo: info)
            for _ in 0..<30 where voice.audioInterrupted == before { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertGreaterThan(voice.audioInterrupted, before)
            XCTAssertFalse(voice.isSpeaking)
            NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(),
                userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue])
            voice.receive(update(2, "这是一个测试回答，耳机拔出或接到电话需要停下。重播。", "succeeded", id: id), allowBarge: false)
            XCTAssertFalse(voice.isSpeaking)
            XCTAssertFalse(voice.isRecording)
        }
    }
}
