import Foundation

/// A local lookup, anchored to an exact saved name. Absence of evidence is
/// not evidence that a person never visited a place.
struct VisitHistoryQuery: Equatable, Sendable {
    enum Detail: Equatable, Sendable { case first, last, count }
    let name: String
    let detail: Detail

    private static let moments: [(String, Detail)] = [
        ("上一次", .last), ("上次", .last), ("最后一次", .last), ("最近一次", .last),
        ("第一次", .first), ("首次", .first)
    ]
    private static let dates = ["什么时候", "哪一天", "哪天", "几月几号"]
    private static let counts = ["多少次", "几次"]
    private static let restricted = ["分享", "上传", "发给", "发送", "转发", "同步", "导出", "删除", "清空", "取消", "提醒",
                                     "研究", "查记忆", "联网", "codex", "联系", "照片", "视频", "备注", "定位", "住址",
                                     "地址", "路线", "开车", "附近", "哪些", "几个", "哪里", "什么时候", "几次", "多少次"]
    static func looksLikeHistory(_ text: String) -> Bool {
        if text.contains("到访记录") || text.contains("我的到访") { return true }
        if ["我去过", "我去了", "我到访过"].contains(where: text.contains) && counts.contains(where: text.contains) { return true }
        return moments.contains(where: { text.contains($0.0) }) && (text.contains("去") || text.contains("到访")) &&
            dates.contains(where: text.contains)
    }

    static func parse(_ text: String) -> Self? {
        var phrase = text
        for prefix in ["帮我查一下", "帮我看看", "帮我查", "查一下", "看看"] where phrase.hasPrefix(prefix) {
            phrase.removeFirst(prefix.count)
            break
        }
        if phrase.hasPrefix("我") { phrase.removeFirst() }
        func result(_ name: String, _ detail: Detail) -> Self? {
            guard (1...48).contains(name.count), !restricted.contains(where: name.contains),
                  !name.contains(where: { "；;，,。！？!?、:：".contains($0) }) else { return nil }
            return Self(name: name, detail: detail)
        }
        if let when = moments.first(where: { phrase.hasPrefix($0.0) }) {
            phrase.removeFirst(when.0.count)
            if phrase.hasPrefix("是") { phrase.removeFirst() }
            if let time = dates.first(where: phrase.hasPrefix) {
                phrase.removeFirst(time.count)
                for verb in ["去的", "到访的", "去", "到访"] where phrase.hasPrefix(verb) {
                    return result(String(phrase.dropFirst(verb.count)), when.1)
                }
            } else if let time = dates.first(where: phrase.hasSuffix) {
                phrase.removeLast(time.count)
                if phrase.hasSuffix("是") { phrase.removeLast() }
                for verb in ["到访", "去"] where phrase.hasPrefix(verb) {
                    return result(String(phrase.dropFirst(verb.count)), when.1)
                }
            }
            return nil
        }
        for verb in ["去过", "去了", "到访过"] where phrase.hasPrefix(verb) {
            phrase.removeFirst(verb.count)
            for count in counts {
                if phrase.hasPrefix(count) { return result(String(phrase.dropFirst(count.count)), .count) }
                if phrase.hasSuffix(count) { return result(String(phrase.dropLast(count.count)), .count) }
            }
            break
        }
        return nil
    }

    func answer(in data: TrailSnapshot) -> DayReply {
        let spots = data.spots.filter { $0.spot.name.trailSearchKey == name }
        let cities = data.cities.filter { $0.city.matches(name) }
        guard spots.count + cities.count <= 1 else {
            return DayReply("有多个同名地点或城市，请先在足迹地图核对，避免把到访记录算到一起。",
                            trail: .map(TrailFilter(term: name)))
        }
        let label: String
        let first: Date?, last: Date?
        let visits: Int
        let link: FootprintRequest
        if let spot = spots.first {
            label = spot.spot.name
            first = spot.earliest
            last = spot.latest
            visits = spot.visits
            link = .spot(spot.id)
        } else if let city = cities.first {
            label = city.city.title
            first = city.first
            last = city.last
            visits = city.count
            link = .city(city.id)
        } else {
            return DayReply("没找到这个名称的到访记录。可以打开足迹地图，核对城市或收藏的店名。",
                            trail: .map(TrailFilter(term: name)))
        }
        let title = "「" + String(label.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(24)) + "」"
        guard visits > 0, let first, let last else {
            return DayReply("已收藏\(title)，还没有到访记录。", trail: link)
        }
        switch detail {
        case .first: return DayReply("\(title)最早的到访记录是 \(first.travelDate())。", trail: link)
        case .last: return DayReply("\(title)最近的到访记录是 \(last.travelDate())。", trail: link)
        case .count: return DayReply("\(title)有 \(visits) 条到访记录。", trail: link)
        }
    }
}
