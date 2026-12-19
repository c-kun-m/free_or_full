import Foundation
import SwiftUI
@preconcurrency import UserNotifications
#if canImport(AlarmKit)
import AlarmKit
import ActivityKit
#endif

// A read-only snapshot of settings available to this iPhone app. It does
// not request authorization, inspect watch data, or schedule any alerts.
struct ReminderAccess: Equatable, Sendable {
    enum Permission: String, Sendable {
        case allowed = "已允许"
        case undecided = "未询问"
        case denied = "已关闭"
        case quiet = "安静送达"
        case temporary = "临时允许"
        case unavailable = "不可用"
        case unknown = "未能确认"

        init(_ status: UNAuthorizationStatus) {
            switch status {
            case .notDetermined: self = .undecided
            case .denied: self = .denied
            case .authorized: self = .allowed
            case .provisional: self = .quiet
            case .ephemeral: self = .temporary
            @unknown default: self = .unknown
            }
        }
    }

    enum Setting: String, Sendable {
        case on = "开启"
        case off = "关闭"
        case unavailable = "不可用"
        case unknown = "未能确认"

        init(_ value: UNNotificationSetting) {
            switch value {
            case .enabled: self = .on
            case .disabled: self = .off
            case .notSupported: self = .unavailable
            @unknown default: self = .unknown
            }
        }
    }

    let notifications: Permission
    let sound: Setting
    let lockScreen: Setting
    let alarm: Permission

    var configurable: Bool {
        [.allowed, .temporary, .quiet].contains(notifications)
    }

    var advice: String {
        switch notifications {
        case .undecided: "确认保存第一条通知提醒时，系统才会询问权限。"
        case .denied: "要试普通通知，请先在设置里允许小管家发送通知。闹钟单独授权。"
        case .quiet: "当前仅安静送达。要测试声音，请调整通知设置。"
        case .temporary: "当前授权有时间限制，测试前请重新确认。"
        case .unavailable, .unknown: "请在 iPhone 设置里核对通知权限。"
        case .allowed:
            if sound != .on {
                "通知声音未确认开启。请先检查声音设置，再试通知朗读。"
            } else if lockScreen != .on {
                "锁定屏幕显示未确认开启。请结合隐私需要，检查锁屏显示设置。"
            } else {
                "通知权限已允许。静音、专注模式和手表设置仍可能影响实际提示。"
            }
        }
    }

    @MainActor
    static func read() async -> Self {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        var alarm: Permission = .unavailable
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            switch AlarmManager.shared.authorizationState {
            case .authorized: alarm = .allowed
            case .denied: alarm = .denied
            case .notDetermined: alarm = .undecided
            @unknown default: alarm = .unknown
            }
        }
        #endif
        return Self(notifications: Permission(settings.authorizationStatus),
                    sound: Setting(settings.soundSetting), lockScreen: Setting(settings.lockScreenSetting),
                    alarm: alarm)
    }
}

final class ForegroundAlerts: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    static let shared = ForegroundAlerts()
    func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification, withCompletionHandler handler: @escaping (UNNotificationPresentationOptions) -> Void) {
        handler([.banner, .list, .sound])
    }
}

@MainActor
final class SystemAlerts: AlertScheduling {
    private let center = UNUserNotificationCenter.current()

    init() { center.delegate = ForegroundAlerts.shared }

    func snapshot() async -> AlertSnapshot {
        let settings = await center.notificationSettings()
        let ids = await center.pendingNotificationRequests().map(\.identifier)
        var result = AlertSnapshot(notices: Set(ids),
            canNotify: [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus),
            audible: settings.soundSetting == .enabled && settings.authorizationStatus == .authorized)
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) {
            let manager = AlarmManager.shared
            if manager.authorizationState == .authorized {
                result.alarms = try? Set(manager.alarms.map(\.id))
            }
        }
        #endif
        return result
    }

    func install(_ item: AgendaItem) async throws {
        guard item.valid else { throw AlertIssue.invalid }
        guard item.active, item.next(after: Date()) != nil else { throw AlertIssue.stale }
        switch item.channel {
        case .list: return
        case .notification:
            guard try await center.requestAuthorization(options: [.alert, .sound]) else { throw AlertIssue.denied }
            let pending = await center.pendingNotificationRequests()
            // Keep space for other app notifications. A weekday schedule uses
            // five identifiers, individually verified after submission.
            guard pending.count + item.notificationIDs.count <= 60 else { throw AlertIssue.tooMany }
        case .alarm:
            #if canImport(AlarmKit)
            if #available(iOS 26.0, *) {
                guard try await AlarmManager.shared.requestAuthorization() == .authorized else { throw AlertIssue.denied }
            } else { throw AlertIssue.unsupported }
            #else
            throw AlertIssue.unsupported
            #endif
        }
        let file = item.spoken ? try await SpokenSound.render(item) : nil
        try Task.checkCancellation()
        guard item.next(after: Date()) != nil else { throw AlertIssue.stale }
        if item.channel == .notification {
            for request in try Self.requests(for: item, audio: file) {
                try Task.checkCancellation()
                try await center.add(request)
            }
            return
        }
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) { try await installAlarm(item, file: file) }
        else { throw AlertIssue.unsupported }
        #else
        throw AlertIssue.unsupported
        #endif
    }

    static func requests(for item: AgendaItem, audio: String?) throws -> [UNNotificationRequest] {
        guard item.channel == .notification, item.active else { throw AlertIssue.invalid }
        let presentation = try ReminderPresentation(item, audio: audio)
        let content = UNMutableNotificationContent()
        content.title = "行程提醒"
        content.body = presentation.title
        content.threadIdentifier = "pa.agenda"
        content.sound = presentation.audio.map { .init(named: .init(rawValue: $0)) } ?? .default
        return try zip(item.notificationIDs, item.triggers).map { id, components in
            let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: item.rule != .once)
            guard trigger.nextTriggerDate() != nil else { throw AlertIssue.stale }
            return UNNotificationRequest(identifier: id, content: content, trigger: trigger)
        }
    }

    func cancel(_ item: AgendaItem) async throws {
        if item.channel == .notification {
            center.removePendingNotificationRequests(withIdentifiers: item.notificationIDs)
            center.removeDeliveredNotifications(withIdentifiers: item.notificationIDs)
            let active = Set(await center.pendingNotificationRequests().map(\.identifier))
            guard active.isDisjoint(with: item.notificationIDs) else { throw AlertIssue.unavailable }
        } else if item.channel == .alarm {
            #if canImport(AlarmKit)
            if #available(iOS 26.0, *) {
                let manager = AlarmManager.shared
                if manager.authorizationState == .authorized, try manager.alarms.contains(where: { $0.id == item.ticket }) {
                    try manager.cancel(id: item.ticket)
                }
            }
            #endif
        }
        SpokenSound.discard(item.ticket)
    }

    func discardOldAudio(keeping tickets: Set<UUID>) { SpokenSound.clean(keeping: tickets) }

    #if canImport(AlarmKit)
    @available(iOS 26.0, *)
    private struct Metadata: AlarmMetadata {}

    @available(iOS 26.0, *)
    private func installAlarm(_ item: AgendaItem, file: String?) async throws {
        let presentation = try ReminderPresentation(item, audio: file)
        let label: LocalizedStringResource = "\(presentation.title)"
        let alert: AlarmPresentation.Alert
        if #available(iOS 26.1, *) {
            alert = AlarmPresentation.Alert(title: label)
        } else {
            alert = AlarmPresentation.Alert(title: label, stopButton: AlarmButton(
                text: "停止", textColor: .white, systemImageName: "stop.circle.fill"))
        }
        let attributes = AlarmAttributes<Metadata>(presentation: AlarmPresentation(alert: alert),
            metadata: Metadata(), tintColor: .teal)
        let schedule: Alarm.Schedule
        if item.rule == .once { schedule = .fixed(item.date) }
        else {
            let days: [Locale.Weekday] = [.sunday,.monday,.tuesday,.wednesday,.thursday,.friday,.saturday]
            let weekly = item.weekdays.map { days[$0 - 1] }
            schedule = .relative(.init(time: .init(hour: item.hour, minute: item.minute), repeats: .weekly(weekly)))
        }
        let sound: AlertConfiguration.AlertSound = presentation.audio.map { .named($0) } ?? .default
        let config = AlarmManager.AlarmConfiguration<Metadata>.alarm(
            schedule: schedule, attributes: attributes, sound: sound)
        _ = try await AlarmManager.shared.schedule(id: item.ticket, configuration: config)
    }
    #endif
}

// Both channels use exactly the same disclosure rules. Never attach audio
// from an earlier ticket when a reminder is edited or made private.
struct ReminderPresentation: Equatable, Sendable {
    let title: String
    let audio: String?

    init(_ item: AgendaItem, audio: String?) throws {
        guard item.valid, item.channel != .list else { throw AlertIssue.invalid }
        let expected = item.spoken ? SpokenSound.filename(item.ticket) : nil
        guard expected == audio else { throw AlertIssue.noSound }
        title = item.displayTitle
        self.audio = audio
    }
}
