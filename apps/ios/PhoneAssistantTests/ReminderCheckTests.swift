import XCTest
@preconcurrency import UserNotifications
@testable import PhoneAssistant

@MainActor
final class ReminderCheckTests: XCTestCase {
    func testReadinessKeepsAlarmAndNotificationAccessSeparate() {
        let noAudio = ReminderAccess(notifications: .allowed, sound: .off, lockScreen: .on, alarm: .allowed)
        XCTAssertTrue(noAudio.configurable)
        XCTAssertTrue(noAudio.advice.contains("声音"))
        let noLock = ReminderAccess(notifications: .allowed, sound: .on, lockScreen: .off, alarm: .denied)
        XCTAssertTrue(noLock.advice.contains("锁定屏幕"))
        let disabled = ReminderAccess(notifications: .denied, sound: .on, lockScreen: .on, alarm: .allowed)
        XCTAssertFalse(disabled.configurable)
        XCTAssertTrue(disabled.advice.contains("单独授权"))
        let notYet = ReminderAccess(notifications: .undecided, sound: .off, lockScreen: .off, alarm: .unavailable)
        XCTAssertFalse(notYet.configurable)
        XCTAssertTrue(notYet.advice.contains("确认保存"))
        XCTAssertEqual(ReminderAccess.Permission(.provisional), .quiet)
        XCTAssertEqual(ReminderAccess.Permission(.ephemeral), .temporary)
        XCTAssertEqual(ReminderAccess.Setting(.notSupported), .unavailable)
    }

    func testReadingStatusDoesNotAskForPermissionOrSchedule() async {
        let center = UNUserNotificationCenter.current()
        let before = await center.notificationSettings().authorizationStatus
        let original = Set(await center.pendingNotificationRequests().map(\.identifier))
        let current = await ReminderAccess.read()
        let after = await center.notificationSettings().authorizationStatus
        let pending = Set(await center.pendingNotificationRequests().map(\.identifier))
        XCTAssertEqual(before, after)
        XCTAssertEqual(current.notifications, ReminderAccess.Permission(before))
        XCTAssertEqual(original, pending)
    }

    func testW01W02ActualNotificationRequestIsChannelSpecific() throws {
        let now = Date()
        let reminder = ReminderSample.notice.draft(at: now).item
        XCTAssertEqual(reminder.channel, .notification)
        XCTAssertEqual(reminder.rule, .once)
        let requests = try SystemAlerts.requests(for: reminder, audio: nil)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(request.identifier, reminder.notificationIDs.first)
        XCTAssertEqual(request.content.title, "行程提醒")
        XCTAssertEqual(request.content.body, "蓝杯测试一")
        XCTAssertTrue(request.content.userInfo.isEmpty)
        XCTAssertNotNil(request.content.sound)
        let trigger = try XCTUnwrap(request.trigger as? UNCalendarNotificationTrigger)
        XCTAssertFalse(trigger.repeats)
        XCTAssertEqual(trigger.nextTriggerDate(), reminder.date)
        var schedule = AlertSnapshot(notices: [request.identifier], canNotify: true, audible: true)
        XCTAssertEqual(schedule.delivery(for: reminder, now: now), .ready)
        schedule.audible = false
        XCTAssertEqual(schedule.delivery(for: reminder, now: now), .quiet)
        schedule.canNotify = false
        XCTAssertEqual(schedule.delivery(for: reminder, now: now), .needsSetup)
    }

    func testW03AlarmDoesNotAlsoEmitANotification() throws {
        let now = Date()
        let alarm = ReminderSample.alarm.draft(at: now).item
        XCTAssertThrowsError(try SystemAlerts.requests(for: alarm, audio: nil))
        XCTAssertEqual(try ReminderPresentation(alarm, audio: nil).title, "蓝杯测试二")
        var state = AlertSnapshot(alarms: [alarm.ticket])
        XCTAssertEqual(state.delivery(for: alarm, now: now), .ready)
        state.alarms = nil
        XCTAssertEqual(state.delivery(for: alarm, now: now), .unavailable)
        state.alarms = []
        XCTAssertEqual(state.delivery(for: alarm, now: now), .needsSetup)
        XCTAssertEqual(state.delivery(for: alarm, now: alarm.date), .passed)
    }

    func testW05AudioBelongsToExactlyOneTicket() throws {
        let notice = ReminderSample.voiceNotice.draft(at: Date()).item
        let alarm = ReminderSample.voiceAlarm.draft(at: Date()).item
        XCTAssertNotEqual(notice.title, alarm.title)
        for item in [notice, alarm] {
            let name = SpokenSound.filename(item.ticket)
            let payload = try ReminderPresentation(item, audio: name)
            XCTAssertEqual(payload.title, item.title)
            XCTAssertEqual(payload.audio, name)
            XCTAssertThrowsError(try ReminderPresentation(item, audio: nil))
            XCTAssertThrowsError(try ReminderPresentation(item, audio: SpokenSound.filename(UUID())))
        }
        let requests = try SystemAlerts.requests(for: notice, audio: SpokenSound.filename(notice.ticket))
        XCTAssertEqual(requests.first?.content.body, "记得带蓝色水杯")
        XCTAssertNotNil(requests.first?.content.sound)
    }

    func testW06PrivateRemindersNeverContainTitleOrAudio() throws {
        var item = ReminderSample.hidden.draft(at: Date()).item
        let request = try XCTUnwrap(SystemAlerts.requests(for: item, audio: nil).first)
        XCTAssertEqual(request.content.body, "你有一项行程")
        XCTAssertFalse(request.content.title.contains(item.title))
        XCTAssertTrue(request.content.subtitle.isEmpty && request.content.userInfo.isEmpty)
        for channel in [AlertChannel.notification, .alarm] {
            item.channel = channel
            item.spoken = false
            let payload = try ReminderPresentation(item, audio: nil)
            XCTAssertNil(payload.audio)
            XCTAssertEqual(payload.title, "你有一项行程")
            XCTAssertThrowsError(try ReminderPresentation(item, audio: SpokenSound.filename(item.ticket)))
            item.spoken = true
            XCTAssertThrowsError(try ReminderPresentation(item, audio: SpokenSound.filename(item.ticket)))
        }
        item.channel = .list
        item.spoken = false
        XCTAssertThrowsError(try ReminderPresentation(item, audio: nil))
    }

    func testSamplesAreIndependentDraftsAndLeaveTimeForApproval() throws {
        for second in 0..<60 {
            let now = Date(timeIntervalSince1970: 1_750_000_020 + Double(second))
            for sample in ReminderSample.allCases {
                let first = sample.draft(at: now).item
                XCTAssertTrue(first.valid)
                XCTAssertEqual(first.revision, 0)
                XCTAssertEqual(first.rule, .once)
                XCTAssertNotEqual(first.ticket, sample.draft(at: now).item.ticket)
                XCTAssertTrue((120..<180).contains(first.date.timeIntervalSince(now)))
            }
        }
    }
}
