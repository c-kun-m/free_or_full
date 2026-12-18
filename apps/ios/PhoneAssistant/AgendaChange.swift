import Foundation

struct AgendaChange: Equatable, Sendable {
    enum Operation: Equatable, Sendable {
        case pause, resume, delete, finish, shift(Int), reschedule(String)

        var label: String {
            switch self {
            case .pause: "暂停提醒"
            case .resume: "恢复提醒"
            case .delete: "删除行程"
            case .finish: "标为完成"
            case .shift, .reschedule: "确认改期"
            }
        }
    }
    var operation: Operation
    var keyword: String
    var channel: AlertChannel?
    var dayOffset: Int?
    var hour: Int?
    var minute: Int?
    var rule: RepeatRule?

    private static let unclear: LocalCommand = .clarify("请指定一项已有的闹钟或行程，例如「暂停明天八点的闹钟」「把开会提醒推迟 15 分钟」。")
    private static let clock = #"(?:(?:上午|早上|中午|下午|晚上|凌晨|晚|早))?[0-9一二两三四五六七八九十零〇]{1,3}(?:点钟?|时|:)(?:半|一刻|三刻|[0-9一二两三四五六七八九十零〇]{1,3}分?)?"#
    private static let signals = ["闹钟","闹铃","提醒","行程","定时器","倒计时"]

    static func parse(_ raw: String, now: Date, calendar: Calendar) -> LocalCommand? {
        var text = raw.folding(options: .widthInsensitive, locale: Locale(identifier: "zh_CN"))
            .filter { !$0.isWhitespace && !"，,。!！".contains($0) }
        guard text.count <= 256, signals.contains(where: text.contains),
              !["如何","怎么","为什么","能不能","实现","设计","原理","代码","研究"].contains(where: text.hasPrefix) else { return nil }
        for prefix in ["请帮我","帮我","麻烦","请","把","将"] where text.hasPrefix(prefix) { text.removeFirst(prefix.count) }
        let operations: [(String, Operation)] = [("暂时关闭",.pause),("取消",.pause),("暂停",.pause),("关闭",.pause),
                                               ("关掉",.pause),("恢复",.resume),("重新开启",.resume),("删除",.delete),
                                               ("删掉",.delete),("完成",.finish)]
        var action: Operation?
        if let (word, op) = operations.first(where: { text.hasPrefix($0.0) || text.hasSuffix($0.0) }) {
            if text.hasPrefix(word) { text.removeFirst(word.count) }
            else { text.removeLast(word.count) }
            action = op
        } else {
            for marker in ["调整到","修改到","改到","改成","改为","挪到","推迟","延后","提前"] {
                guard let pos = text.range(of: marker), Self.signals.contains(where: text[..<pos.lowerBound].contains) else { continue }
                let value = String(text[pos.upperBound...])
                text = String(text[..<pos.lowerBound])
                if ["推迟","延后","提前"].contains(marker) && !value.hasPrefix("到") {
                    let factor = marker == "提前" ? -1 : 1
                    let minutes: Int
                    if value == "半小时" { minutes = 30 }
                    else if value.hasSuffix("分钟"), let n = Yuan.number(String(value.dropLast(2))) { minutes = n }
                    else if value.hasSuffix("小时"), let n = Yuan.number(String(value.dropLast(2))) { minutes = n * 60 }
                    else { return unclear }
                    guard (1...10080).contains(minutes) else { return unclear }
                    action = .shift(factor * minutes)
                } else {
                    let target = value.hasPrefix("到") ? String(value.dropFirst()) : value
                    guard target.range(of: #"^(今天|明天|后天|明早|明晚|今晚|今早)?"# + clock + "$", options: .regularExpression) != nil else {
                        return unclear
                    }
                    action = .reschedule(target)
                }
                break
            }
        }
        guard let action else { return nil }
        let channel: AlertChannel? = text.contains("闹钟") || text.contains("闹铃") ? .alarm : nil
        var edit = AgendaChange(operation: action, keyword: "", channel: channel)
        for (day, offset, part) in [("明天",1,""),("今天",0,""),("后天",2,""),("明早",1,"早上"),("明晚",1,"晚上"),("今晚",0,"晚上"),("今早",0,"早上")] {
            if text.contains(day) {
                guard edit.dayOffset == nil else { return unclear }
                edit.dayOffset = offset
                text = text.replacingOccurrences(of: day, with: part)
            }
        }
        for (name, repeatRule) in [("每天", RepeatRule.daily), ("工作日",.workdays), ("每周",.weekly)] where text.contains(name) {
            guard edit.rule == nil else { return unclear }
            edit.rule = repeatRule
            text = text.replacingOccurrences(of: name, with: "")
        }
        if let time = text.range(of: clock, options: .regularExpression) {
            guard case .agenda(let at) = AgendaCommands.parse("明天" + String(text[time]) + "提醒我核对", now: now, calendar: calendar) else { return unclear }
            edit.hour = at.hour
            edit.minute = at.minute
            text.removeSubrange(time)
        }
        for signal in signals { text = text.replacingOccurrences(of: signal, with: "") }
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: "的「」“”"))
        guard !["全部","所有","每一个","最近一个"].contains(text), text.count <= 64, !text.contains(":"),
              !text.contains("分钟"), !text.contains("点") else { return unclear }
        edit.keyword = text
        return .changeAgenda(edit)
    }

    func candidates(_ rows: [AgendaItem], now: Date, calendar: Calendar = BookPeriod.calendar) -> [AgendaOption] {
        rows.compactMap { old -> AgendaOption? in
            guard channel == nil || old.channel == channel, rule == nil || old.rule == rule,
                  keyword.isEmpty || old.title.filter({ !$0.isWhitespace }).localizedCaseInsensitiveContains(keyword),
                  !old.finished || operation == .delete else { return nil }
            var event = old
            event.paused = false
            event.finished = false
            let next: Date
            if let dayOffset {
                let day = BookPeriod.day.interval(at: now, offset: dayOffset, calendar: calendar)
                guard let occurrence = event.occurrence(in: day, calendar: calendar) else { return nil }
                next = occurrence
            } else {
                next = event.next(after: now, calendar: calendar) ?? old.date
            }
            if let hour, let minute {
                guard calendar.component(.hour, from: next) == hour, calendar.component(.minute, from: next) == minute else { return nil }
            }
            var changed = old
            switch operation {
            case .pause:
                guard old.active, next > now else { return nil }
                changed.paused = true
            case .resume:
                guard old.paused, next > now else { return nil }
                changed.paused = false
            case .finish:
                guard old.rule == .once else { return nil }
                changed.finished = true
            case .delete: break
            case .shift(let minutes):
                guard let date = calendar.date(byAdding: .minute, value: minutes, to: next), date > now,
                      old.rule == .once || calendar.isDate(date, inSameDayAs: next) else { return nil }
                changed.setTime(date, calendar: calendar)
            case .reschedule(let phrase):
                let specifiedDay = ["明","今","后天"].contains(where: phrase.hasPrefix)
                guard old.rule == .once || !specifiedDay else { return nil }
                // A bare time means the existing date. Never silently move a
                // past time to tomorrow, or replace a repeat with a one-off.
                let anchor = specifiedDay ? now : calendar.startOfDay(for: next).addingTimeInterval(-60)
                let expression = specifiedDay ? phrase : ("明天" + phrase)
                guard case .agenda(let target) = AgendaCommands.parse(expression + "提醒我核对", now: anchor, calendar: calendar),
                      old.rule != .once || target.date > now else { return nil }
                changed.setTime(target.date, calendar: calendar)
            }
            return AgendaOption(original: old, value: changed, matched: next)
        }.sorted { $0.matched < $1.matched }
    }
}

struct AgendaOption: Identifiable, Sendable {
    let original: AgendaItem
    let value: AgendaItem
    let matched: Date
    var id: UUID { original.id }
}

struct AgendaReview: Identifiable, Sendable {
    let id = UUID()
    let change: AgendaChange
    let options: [AgendaOption]
    let original: String
}
