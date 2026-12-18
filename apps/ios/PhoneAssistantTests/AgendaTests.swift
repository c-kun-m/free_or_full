import XCTest
@preconcurrency import AVFoundation
@testable import PhoneAssistant

@MainActor
private final class FakeAlerts: AlertScheduling {
    var current = AlertSnapshot(canNotify: true, audible: true)
    var failAfterPartial: AlertIssue?
    var refuseCancel = false
    var installs: [UUID] = []
    var removals: [UUID] = []
    var retained = Set<UUID>()

    func snapshot() async -> AlertSnapshot { current }
    func install(_ item: AgendaItem) async throws {
        installs.append(item.ticket)
        if let failure = failAfterPartial {
            if let first = item.notificationIDs.first { current.notices.insert(first) }
            throw failure
        }
        if item.channel == .alarm { current.alarms?.insert(item.ticket) }
        else { current.notices.formUnion(item.notificationIDs) }
    }
    func cancel(_ item: AgendaItem) async throws {
        if refuseCancel { throw AlertIssue.unavailable }
        removals.append(item.ticket)
        current.alarms?.remove(item.ticket)
        current.notices.subtract(item.notificationIDs)
    }
    func discardOldAudio(keeping tickets: Set<UUID>) { retained = tickets }
}

@MainActor
final class AgendaTests: XCTestCase {
    var cal: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .gmt
        return calendar
    }
    private func date(_ day: Int, _ hour: Int, _ minute: Int) throws -> Date {
        try XCTUnwrap(cal.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute)))
    }

    func testUsageDescriptionsAreInApp() throws {
        for key in ["NSAlarmKitUsageDescription","NSMicrophoneUsageDescription","NSSpeechRecognitionUsageDescription","NSLocalNetworkUsageDescription"] {
            let text = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: key) as? String, key)
            XCTAssertFalse(text.isEmpty)
        }
    }

    func testSpokenDatesAndAmbiguities() throws {
        let now = try date(18, 14, 0) // Friday
        let inputs: [(String, Int, Int, Int, String, RepeatRule, AlertChannel)] = [
            ("明早八点半提醒我带电脑",19,8,30,"带电脑",.once,.notification),
            ("提醒我20分钟后关火",18,14,20,"关火",.once,.notification),
            ("每个工作日早上七点四十五分提醒我打卡",21,7,45,"打卡",.workdays,.notification),
            ("今晚八点一刻提醒我给妈妈打电话",18,20,15,"给妈妈打电话",.once,.notification),
            ("每周一早上七点叫我起床",21,7,0,"起床",.weekly,.alarm),
            ("帮我设个闹钟，明天 7:05 开会",19,7,5,"开会",.once,.alarm),
            ("晚上九点提醒我复盘",18,21,0,"复盘",.once,.notification),
            ("每天 09:00 提醒我喝水",19,9,0,"喝水",.daily,.notification),
            ("12月25日中午十二点提醒我取快递",25,12,0,"取快递",.once,.notification),
            ("下周五上午十点提醒我打印",25,10,0,"打印",.once,.notification)
        ]
        for (text, day, h, m, title, rule, channel) in inputs {
            guard case let .agenda(item) = LocalCommand.parse(text, now: now, calendar: cal)
                else { XCTFail(text); continue }
            let expected = try date(day, h, m)
            XCTAssertEqual(item.next(after: now, calendar: cal), expected, text)
            XCTAssertEqual(item.title, title, text)
            XCTAssertEqual(item.rule, rule, text)
            XCTAssertEqual(item.channel, channel, text)
        }
        for bad in ["提醒我开会","明天下午25点提醒我开会","提醒我今天十点买票","提醒我十点和十一点开会","明天 9:75 提醒我散步","二月三十号九点提醒我复盘","提醒我3秒后出门","每天明早八点提醒我开会"] {
            guard case .clarify = LocalCommand.parse(bad, now: now, calendar: cal) else { XCTFail(bad); continue }
        }
        XCTAssertNil(LocalCommand.parse("你觉得智能闹钟应该怎么开发？"))
        XCTAssertEqual(LocalCommand.parse("明天有哪些行程"), .upcoming(1))
    }

    func testExistingSchedulesAreSelectedNotRecreated() throws {
        let now = try date(18, 14, 0)
        let morning = try date(19, 8, 0)
        let a = AgendaItem(title: "带合同", date: morning, channel: .alarm, calendar: cal)
        let b = AgendaItem(title: "开会", date: morning, channel: .alarm, calendar: cal)
        let c = AgendaItem(title: "开会", date: morning, calendar: cal)
        guard case .agenda(let direct) = LocalCommand.parse("明早八点带合同", now: now, calendar: cal) else { return XCTFail() }
        XCTAssertEqual(direct.date, morning)
        XCTAssertEqual(direct.title, "带合同")
        func options(_ text: String, _ rows: [AgendaItem]? = nil) throws -> [AgendaOption] {
            guard case .changeAgenda(let change) = LocalCommand.parse(text, now: now, calendar: cal) else {
                XCTFail("not an edit " + text)
                return []
            }
            return change.candidates(rows ?? [a,b,c], now: now, calendar: cal)
        }
        let paused = try options("取消明天八点的闹钟")
        XCTAssertEqual(paused.count, 2)
        XCTAssertTrue(paused.allSatisfy { $0.value.paused })
        let shifted = try XCTUnwrap(options("把带合同的闹钟推迟十五分钟").first)
        XCTAssertEqual(shifted.original, a)
        XCTAssertEqual(shifted.value.date, try date(19, 8, 15))
        XCTAssertEqual(shifted.value.id, a.id)
        let moved = try XCTUnwrap(options("把明天八点的带合同闹钟改到九点半").first)
        XCTAssertEqual(moved.value.date, try date(19, 9, 30))
        let changed = try XCTUnwrap(options("把带合同闹钟改到后天下午两点").first)
        XCTAssertEqual(changed.value.date, try date(20, 14, 0))
        XCTAssertTrue(try options("暂停后天的闹钟").isEmpty)
        XCTAssertTrue(try options("关闭今天的行程").isEmpty)
        XCTAssertEqual(try options("删除开会提醒").count, 2)
        var recurring = a
        recurring.rule = .daily
        XCTAssertTrue(try options("把带合同提醒改到明早九点", [recurring]).isEmpty)
        XCTAssertTrue(try options("把带合同提醒推迟20小时", [recurring]).isEmpty)
        recurring.paused = true
        let resumed = try XCTUnwrap(options("恢复每天的带合同闹钟", [recurring]).first)
        XCTAssertFalse(resumed.value.paused)
        for bad in ["删除所有提醒","把开会闹钟改成坏时间","把开会闹钟推迟0分钟"] {
            guard case .clarify = LocalCommand.parse(bad, now: now, calendar: cal) else { XCTFail(bad); continue }
        }
    }

    func testProposedChangeRequiresSelectionAndRetryDoesNotReinstall() async throws {
        let book = DayBook(url: nil)
        let alerts = FakeAlerts()
        let model = AgendaModel(book: book, scheduler: alerts)
        let day = DayModel(book: book)
        let item = AgendaItem(title: "开会", date: Date().addingTimeInterval(3600))
        try await model.save(item)
        let intent = try XCTUnwrap(LocalCommand.parse("把开会提醒推迟半小时"))
        await day.command(intent, original: "把开会提醒推迟半小时")
        let proposed = try XCTUnwrap(day.agendaReview?.options.first)
        XCTAssertEqual(alerts.installs.count, 1)
        let before = try await book.one(AgendaItem.self, id: item.id)
        XCTAssertEqual(before?.date, item.date)
        try await model.save(proposed.value)
        try await model.save(proposed.value)
        XCTAssertEqual(alerts.installs.count, 2)
        XCTAssertEqual(alerts.removals.count, 1)
        XCTAssertEqual(model.entries.count, 1)
        XCTAssertEqual(model.entries.first?.date, item.date.addingTimeInterval(1800))
    }

    func testRecurrenceAndPrivacy() throws {
        let friday = try date(18, 11, 0)
        let after = try date(18, 11, 5)
        var item = AgendaItem(title: "提醒", date: friday, rule: .workdays, calendar: cal)
        XCTAssertEqual(item.notificationIDs.count, 5)
        XCTAssertEqual(item.triggers.compactMap(\.weekday), [2,3,4,5,6])
        XCTAssertEqual(item.next(after: after, calendar: cal), try date(21, 11, 0))
        item.rule = .weekly
        XCTAssertEqual(item.next(after: after, calendar: cal), try date(25, 11, 0))
        item.rule = .once
        XCTAssertNil(item.next(after: after, calendar: cal))
        XCTAssertEqual(item.triggers.first?.timeZone?.secondsFromGMT(), 0)
        item.hideDetail = true
        item.spoken = true
        XCTAssertFalse(item.valid)
        XCTAssertFalse(item.displayTitle.contains(item.title))
        item.spoken = false
        XCTAssertTrue(item.valid)
    }

    func testSavePauseRetryAndDeleteFromSystem() async throws {
        let book = DayBook(url: nil)
        let alerts = FakeAlerts()
        let model = AgendaModel(book: book, scheduler: alerts)
        var item = AgendaItem(title: "带伞", date: Date().addingTimeInterval(5400), rule: .workdays)
        item.spoken = true
        let first = try await model.save(item)
        let second = try await model.save(item)
        XCTAssertEqual(first, .ready)
        XCTAssertEqual(second, .ready)
        XCTAssertEqual(alerts.installs.count, 1)
        XCTAssertEqual(alerts.retained, [item.ticket])
        XCTAssertEqual(alerts.current.notices.count, 5)
        let old = try XCTUnwrap(model.entries.first)
        var edited = old
        edited.title = "带电脑"
        edited.spoken = false
        edited.paused = true
        let paused = try await model.save(edited)
        XCTAssertEqual(paused, .paused)
        XCTAssertTrue(alerts.current.notices.isEmpty)
        XCTAssertTrue(alerts.retained.isEmpty)
        await model.remove(old)
        XCTAssertEqual(model.entries.count, 1)
        var resume = try XCTUnwrap(model.entries.first)
        resume.paused = false
        try await model.save(resume)
        let live = try XCTUnwrap(model.entries.first)
        XCTAssertNotEqual(live.ticket, old.ticket)
        alerts.refuseCancel = true
        await model.remove(live)
        XCTAssertEqual(model.entries.count, 1)
        alerts.refuseCancel = false
        await model.remove(live)
        XCTAssertTrue(model.entries.isEmpty)
        XCTAssertTrue(alerts.current.notices.isEmpty)
    }

    func testPartialDeliveryAndDeniedPermissionNeverClaimSuccess() async throws {
        let store = DayBook(url: nil)
        let alerts = FakeAlerts()
        let model = AgendaModel(book: store, scheduler: alerts)
        let item = AgendaItem(title: "打卡", rule: .workdays)
        alerts.failAfterPartial = .denied
        let state = try await model.save(item)
        XCTAssertTrue(state.warning)
        XCTAssertEqual(model.entries.count, 1)
        XCTAssertTrue(alerts.current.notices.isEmpty)
        let later = AgendaModel(book: store, scheduler: alerts)
        await later.refresh()
        XCTAssertEqual(later.statuses[item.id], .needsSetup)
        XCTAssertEqual(alerts.installs.count, 1)
        alerts.failAfterPartial = nil
        let saved = try XCTUnwrap(later.entries.first)
        try await later.save(saved)
        XCTAssertEqual(later.statuses[item.id], .ready)
        alerts.current.audible = false
        await later.refresh()
        XCTAssertEqual(later.statuses[item.id], .quiet)
        alerts.current.notices.removeAll()
        await later.refresh()
        XCTAssertEqual(later.statuses[item.id], .needsSetup)
        XCTAssertEqual(alerts.installs.count, 2)
    }

    #if targetEnvironment(simulator)
    func testLocalChineseReminderSoundIfVoiceInstalled() async throws {
        guard AVSpeechSynthesisVoice(language: "zh-CN") != nil else {
            throw XCTSkip("This simulator has no Mandarin system voice")
        }
        var item = AgendaItem(title: "记得带伞")
        item.spoken = true
        defer { SpokenSound.discard(item.ticket) }
        let name = try await SpokenSound.render(item)
        let file = URL.libraryDirectory.appending(path: "Sounds").appending(path: name)
        let source = try AVAudioFile(forReading: file)
        let seconds = Double(source.length) / source.fileFormat.sampleRate
        print(String(format: "iOS agenda generated Chinese audio %.2fs", seconds))
        XCTAssertGreaterThan(seconds, 0.25)
        XCTAssertLessThan(seconds, 28.0)
        SpokenSound.clean(keeping: [item.ticket])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        SpokenSound.discard(item.ticket)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }
    #endif

    func testPCMFileIsPlayableAndBounded() async throws {
        let path = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: path) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 22050, channels: 1))
        let data = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 11025))
        data.frameLength = 11025
        if let ptr = data.floatChannelData?.pointee { ptr.update(repeating: 0, count: 11025) }
        let end = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1))
        end.frameLength = 0
        let writer = SpeechFileWriter(path: path)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            if writer.start(c) { writer.append(data); writer.append(end); writer.abort() }
        }
        let result = try AVAudioFile(forReading: path)
        XCTAssertEqual(result.length, 11025)
        XCTAssertEqual(result.fileFormat.settings[AVLinearPCMBitDepthKey] as? Int, 16)
        let empty = SpeechFileWriter(path: path)
        do {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                if empty.start(c) { empty.append(end) }
            }
            XCTFail("empty audio accepted")
        } catch AlertIssue.noSound {}
    }
}
