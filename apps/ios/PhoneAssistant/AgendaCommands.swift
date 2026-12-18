import Foundation

enum AgendaCommands {
    private static let dayWords = ["后天","明天","今天","明早","今晚","明晚","今早"]
    private static let hint = "请说清提醒时间和事项，例如「明早八点半提醒我带电脑」或「20 分钟后提醒我关火」。"
    private static let signals = ["提醒","闹钟","叫我","行程","设个闹铃","倒计时","定时器"]
    private static let numbers = "[0-9一二两三四五六七八九十百零〇]"

    static func parse(_ input: String, now: Date, calendar: Calendar) -> LocalCommand? {
        var t = input.folding(options: .widthInsensitive, locale: Locale(identifier: "zh_CN"))
            .filter { !$0.isWhitespace && !",，。；;!！?".contains($0) }
        if !signals.contains(where: { t.contains($0) }),
           t.range(of: #"^(?:明早|明天|今天|后天|今晚|明晚)(?:上午|下午|晚上|早上)?[0-9一二两三四五六七八九十零〇]{1,3}(?:点钟?|时|:)(?:半|一刻|三刻|[0-9一二两三四五六七八九十零〇]{1,3}分?)?(?:带|拿|取|去|开会|出发|接|还书|寄|交|买|上课|出门)"#, options: .regularExpression) != nil {
            t += "提醒"
        }
        guard signals.contains(where: { t.contains($0) }) ||
            ["今天有什么安排","明天有什么安排","今天还有什么安排","今天有哪些安排","明天有哪些安排"].contains(t) else { return nil }
        if ["怎么","为什么","能不能","原理","设计","开发","实现","研究","请问","代码","如何"].contains(where: { t.contains($0) }) { return nil }
        if ["有哪些","有什么","还有什么","查一下","看看","查看","列出"].contains(where: { t.contains($0) }) {
            if t.contains("周") || t.contains("月") { return .clarify("目前可以查看今天、明天或后天的行程。") }
            return .upcoming(t.contains("明天") ? 1 : (t.contains("后天") ? 2 : 0))
        }
        if ["取消","修改","关掉","删除","关闭","推迟","暂停","不要提醒","别提醒"].contains(where: { t.hasPrefix($0) || t.hasPrefix("帮我" + $0) }) {
            return .clarify("请在「今日」的行程列表中选择要修改、暂停或删除的那一条。")
        }
        guard !t.contains("-"), !t.contains("负"), !t.contains(".."), !t.contains("点半小时") else { return .clarify(hint) }
        let channel: AlertChannel = t.contains("闹钟") || t.contains("闹铃") || t.contains("叫我起床") ? .alarm : .notification
        var rule = RepeatRule.once
        var title = ""
        let spoken = t.contains("语音提醒") || t.contains("朗读提醒")
        let optionalWords = ["请帮我","帮我","给我","麻烦","请","设一个","设置一个","设置","定一个","定个","设个","加一个","安排一个","添加","新建"]
        func clean(_ remainder: String) -> String {
            var out = remainder
            for prefix in optionalWords where out.hasPrefix(prefix) { out.removeFirst(prefix.count) }
            for token in ["设置一个闹钟","设一个闹钟","定一个闹钟","设个闹钟","定个闹钟","设个闹铃","闹钟","语音提醒我","朗读提醒我","提醒一下我","提醒我","叫我","语音提醒","朗读提醒","提醒","行程","倒计时","定时器"] {
                out = out.replacingOccurrences(of: token, with: "")
            }
            out = out.trimmingCharacters(in: CharacterSet(charactersIn: "：:，,。!！?？"))
            if out.first == "的" { out.removeFirst() }
            if out.hasPrefix("我") && out.count > 1 { out.removeFirst() }
            return out
        }
        func result(_ date: Date) -> LocalCommand {
            if title.isEmpty && channel == .alarm { title = "闹钟" }
            if title.isEmpty && (input.contains("倒计时") || input.contains("定时器")) { title = "计时结束" }
            guard !title.isEmpty, title.count <= 120 else { return .clarify(hint) }
            var item = AgendaItem(title: title, date: date, channel: channel, rule: rule, calendar: calendar)
            item.spoken = spoken
            guard item.valid else { return .clarify("语音提醒的事项最多 48 字，请缩短内容。") }
            guard item.next(after: now, calendar: calendar) != nil else { return .clarify("这个时间已经过去，请指定未来的提醒时间。") }
            return .agenda(item)
        }

        t = t.replacingOccurrences(of: "半小时后", with: "30分钟后")
        if t.contains(".") && (t.contains("分钟") || t.contains("小时")) { return .clarify(hint) }
        if let duration = match("("+numbers+"{1,4})(分钟|小时)(之后|以后|后)", in: t) {
            guard let n = numeral(duration.groups[0]), n > 0 else { return .clarify(hint) }
            let minutes = n * (duration.groups[1] == "小时" ? 60 : 1)
            guard minutes <= 7 * 24 * 60, !t.contains("每"), !t.contains("点"), !t.contains(":"),
                  !dayWords.contains(where: { t.contains($0) }) else { return .clarify(hint) }
            t.removeSubrange(duration.range)
            if t.contains("小时") || t.contains("分钟") || t.contains("秒") { return .clarify(hint) }
            title = clean(t)
            // Round up to the next minute so a relative reminder never fires early.
            let target = now.addingTimeInterval(TimeInterval(minutes * 60))
            let date = Date(timeIntervalSince1970: ceil(target.timeIntervalSince1970 / 60) * 60)
            return result(date)
        }

        var day: Date?
        if let phrase = ["每个工作日","每周一到周五","每周一至周五","工作日"].first(where: { t.contains($0) }) {
            rule = .workdays
            t = t.replacingOccurrences(of: phrase, with: "")
        } else if let phrase = ["每天","每日"].first(where: { t.contains($0) }) {
            rule = .daily
            t = t.replacingOccurrences(of: phrase, with: "")
        } else if let weekly = match("(每|下)?(?:星期|周)([一二三四五六日天1-7])", in: t) {
            let days = ["一":2,"二":3,"三":4,"四":5,"五":6,"六":7,"日":1,"天":1]
            guard let weekday = days[weekly.groups[1]] ?? Int(weekly.groups[1]).map({ $0 % 7 + 1 }) else { return .clarify(hint) }
            let prefix = weekly.groups[0]
            if prefix == "每" { rule = .weekly }
            let today = calendar.component(.weekday, from: now)
            var distance = (weekday - today + 7) % 7
            if prefix == "下" { distance = 7 - ((today + 5) % 7) + (weekday + 5) % 7 }
            day = calendar.date(byAdding: .day, value: distance, to: now)
            t.removeSubrange(weekly.range)
        } else if let md = match("("+numbers+"{1,3})月("+numbers+"{1,3})(?:日|号)", in: t) {
            guard let month = numeral(md.groups[0]), let date = numeral(md.groups[1]) else { return .clarify(hint) }
            let year = calendar.component(.year, from: now)
            let hasPassed = month < calendar.component(.month, from: now) ||
                (month == calendar.component(.month, from: now) && date < calendar.component(.day, from: now))
            guard let target = calendar.date(from: DateComponents(year: year + (hasPassed ? 1 : 0), month: month, day: date)),
                  calendar.component(.day, from: target) == date, calendar.component(.month, from: target) == month else { return .clarify("日期无效，请检查月份和日期。") }
            day = target
            t.removeSubrange(md.range)
        } else if let token = dayWords.first(where: { t.contains($0) }) {
            let plus = token.hasPrefix("明") ? 1 : (token.hasPrefix("后") ? 2 : 0)
            day = calendar.date(byAdding: .day, value: plus, to: now)
            let marker = token.hasSuffix("早") ? "早上" : (token.hasSuffix("晚") ? "晚上" : "")
            t = t.replacingOccurrences(of: token, with: marker)
        }
        if t.contains("每") || t.contains("周") || t.contains("星期") || t.contains("年") || t.contains("月") ||
            dayWords.contains(where: { t.contains($0) }) { return .clarify("请一次指定一个日期或重复规则。") }
        let pattern = "(凌晨|清晨|早晨|早上|上午|中午|下午|傍晚|晚上|夜里|早|晚)?("+numbers+"{1,3})(?:点钟?|时|:)(半|一刻|三刻|"+numbers+"{1,3}分?)?"
        guard let clock = match(pattern, in: t), var hour = numeral(clock.groups[1]), (0...23).contains(hour) else { return .clarify(hint) }
        let marker = clock.groups[0]
        let part = clock.groups[2]
        if t[clock.range].contains(":") && part.isEmpty { return .clarify(hint) }
        let minute: Int
        switch part {
        case "": minute = 0
        case "半": minute = 30
        case "一刻": minute = 15
        case "三刻": minute = 45
        default:
            let digits = part.hasSuffix("分") ? String(part.dropLast()) : part
            guard let m = numeral(digits), m < 60 else { return .clarify(hint) }
            minute = m
        }
        if ["下午","傍晚","晚上","晚","夜里","中午"].contains(marker) {
            if hour == 0 || hour > 12 || hour == 12 && ["晚","晚上","夜里"].contains(marker) { return .clarify("请用 24 小时制说明时间，例如 00:00 或 12:00。") }
            if hour < 12 && !(marker == "中午" && hour >= 10) { hour += 12 }
        } else if !marker.isEmpty {
            if hour == 12 && marker == "凌晨" { hour = 0 }
            else if hour >= 12 { return .clarify(hint) }
        }
        t.removeSubrange(clock.range)
        guard !t.contains(":"), !t.contains("分钟"), !t.contains("小时"), !t.contains("秒"),
              match(numbers+"(?:点|时)", in: t) == nil else { return .clarify(hint) }
        title = clean(t)
        let base = day ?? now
        guard var target = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: base, matchingPolicy: .strict),
              calendar.isDate(target, inSameDayAs: base) else { return .clarify("当地没有这个时间，请换一个时间。") }
        if day == nil && target <= now && rule == .once {
            guard let next = calendar.date(byAdding: .day, value: 1, to: target) else { return .clarify(hint) }
            target = next
        }
        return result(target)
    }

    private static func numeral(_ text: String) -> Int? {
        let digits = text.count > 1 && text.hasPrefix("零") ? String(text.dropFirst()) : text
        return Yuan.number(digits)
    }

    private static func match(_ expression: String, in text: String) -> (range: Range<String.Index>, groups: [String])? {
        guard let regex = try? NSRegularExpression(pattern: expression),
              let found = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(found.range, in: text) else { return nil }
        let groups: [String] = (1..<found.numberOfRanges).map { index in
            guard let r = Range(found.range(at: index), in: text) else { return "" }
            return String(text[r])
        }
        return (range, groups)
    }
}
