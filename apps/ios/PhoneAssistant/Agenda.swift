import Foundation

enum AlertChannel: String, Codable, Identifiable, CaseIterable, Sendable {
    case list = "只记行程", notification = "本地通知", alarm = "系统闹钟"
    var id: Self { self }
    var symbol: String {
        switch self { case .list: "calendar"; case .notification: "bell"; case .alarm: "alarm" }
    }
    static var supported: [Self] {
        #if canImport(AlarmKit)
        if #available(iOS 26.0, *) { return allCases }
        #endif
        return [.list, .notification]
    }
}

enum RepeatRule: String, Codable, Identifiable, CaseIterable, Sendable {
    case once = "仅一次", daily = "每天", workdays = "周一至周五", weekly = "每周"
    var id: Self { self }
}

struct AgendaItem: DayEntry {
    static let tableKey = "agenda"
    var id: UUID = UUID()
    var revision = 0
    var ticket = UUID()
    var title: String
    var date: Date
    var channel: AlertChannel
    var rule: RepeatRule
    var spoken = false
    var hideDetail = false
    var finished = false
    var paused = false
    private(set) var hour: Int
    private(set) var minute: Int
    private(set) var weekday: Int

    init(title: String = "", date: Date = Date().addingTimeInterval(3600), channel: AlertChannel = .notification,
         rule: RepeatRule = .once, calendar: Calendar = BookPeriod.calendar) {
        self.title = title
        self.channel = channel
        self.rule = rule
        self.date = calendar.dateInterval(of: .minute, for: date)?.start ?? date
        hour = calendar.component(.hour, from: date)
        minute = calendar.component(.minute, from: date)
        weekday = calendar.component(.weekday, from: date)
    }

    mutating func setTime(_ value: Date, calendar: Calendar = BookPeriod.calendar) {
        date = calendar.dateInterval(of: .minute, for: value)?.start ?? value
        hour = calendar.component(.hour, from: date)
        minute = calendar.component(.minute, from: date)
        weekday = calendar.component(.weekday, from: date)
    }

    var valid: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && title.count <= 120 &&
        date.timeIntervalSince1970.isFinite && (0...23).contains(hour) && (0...59).contains(minute) &&
        (1...7).contains(weekday) && (!spoken || (!hideDetail && channel != .list && title.count <= 48)) &&
        (!finished || rule == .once)
    }
    var active: Bool { !finished && !paused }
    var displayTitle: String { hideDetail ? "你有一项行程" : title }
    var recurrence: String {
        if rule != .weekly { return rule.rawValue }
        return "每周" + ["日","一","二","三","四","五","六"][max(0, min(6, weekday - 1))]
    }
    var weekdays: [Int] {
        switch rule {
        case .once: []
        case .daily: Array(1...7)
        case .workdays: Array(2...6)
        case .weekly: [weekday]
        }
    }

    // Single occurrences keep an absolute instant. Recurring events use the
    // local wall clock even after a time-zone change. Workdays mean Mon–Fri.
    func next(after now: Date, calendar: Calendar = BookPeriod.calendar) -> Date? {
        if !active { return nil }
        if rule == .once { return date > now ? date : nil }
        let today = calendar.startOfDay(for: now)
        for i in 0...7 {
            guard let day = calendar.date(byAdding: .day, value: i, to: today),
                  weekdays.contains(calendar.component(.weekday, from: day)),
                  let candidate = calendar.date(bySettingHour: hour, minute: minute, second: 0,
                    of: day, matchingPolicy: .nextTime, repeatedTimePolicy: .first),
                  candidate > now, calendar.isDate(candidate, inSameDayAs: day) else { continue }
            return candidate
        }
        return nil
    }

    func occurrence(in interval: DateInterval, calendar: Calendar = BookPeriod.calendar) -> Date? {
        guard let event = next(after: interval.start.addingTimeInterval(-1), calendar: calendar),
              event >= interval.start, event < interval.end else { return nil }
        return event
    }

    // One identifier per independently cancellable system request.
    var notificationIDs: [String] {
        guard channel == .notification else { return [] }
        let prefix = "pa.agenda." + ticket.uuidString + "."
        return (rule == .workdays ? weekdays : [0]).map { prefix + String($0) }
    }

    var triggers: [DateComponents] {
        if rule == .once {
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
            var fixed = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
            fixed.timeZone = cal.timeZone
            return [fixed]
        }
        let wall = DateComponents(hour: hour, minute: minute, second: 0)
        if rule == .daily { return [wall] }
        return weekdays.map { day in
            var result = wall
            result.weekday = day
            return result
        }
    }
}

enum AlertIssue: LocalizedError, Equatable {
    case denied, unsupported, stale, noSound, unavailable, tooMany, invalid, conflict
    var errorDescription: String? {
        switch self {
        case .denied: "没有提醒权限，可到系统设置中允许后再试。"
        case .unsupported: "这台设备不支持系统闹钟。可以改用本地通知。"
        case .stale: "提醒时间已过，请选择未来的时间。"
        case .noSound: "没有生成可用的本机语音。可缩短内容，检查中文系统语音，或改用提示音。"
        case .unavailable: "系统未确认提醒安排，请检查授权或稍后再试。"
        case .tooMany: "已达到本机提醒容量，请先暂停或清理旧提醒。"
        case .invalid: "请核对行程标题、时间和朗读设置。"
        case .conflict: "正在处理其他行程，请稍后再试。"
        }
    }
}

enum Delivery: Equatable, Sendable {
    case ready, quiet, needsSetup, recorded, paused, completed, passed, unavailable, failed(String)

    var text: String {
        switch self {
        case .ready: "已安排"
        case .quiet: "已安排，通知声音受限"
        case .needsSetup: "尚未安排，请检查权限并重试"
        case .recorded: "仅记录"
        case .paused: "已暂停"
        case .completed: "已完成"
        case .passed: "时间已过"
        case .unavailable: "无法核对系统状态"
        case .failed(let description): description
        }
    }
    var warning: Bool {
        switch self { case .needsSetup, .quiet, .unavailable, .failed: true; default: false }
    }
}
