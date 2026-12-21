import Foundation

/// A spoken lookup only reads the private collection. New location requests,
/// Apple Maps searches, edits and research still need an explicit user action.
enum SavedTrailQuery: Equatable, Sendable {
    case cities
    case places(TrailFilter)
    case history(VisitHistoryQuery)
    case review(VisitRecapQuery)

    static func spoken(_ phrase: String, enabled: Bool) -> Self? {
        guard enabled, phrase.utf8.count <= 360, ResearchPrompt.parse(phrase) == nil,
              OfflineLookup.parse(phrase) == nil else { return nil }
        let q = phrase.trailSearchKey
        let questions = ["哪些", "几个", "几家", "几座", "多少", "有没有"]
        let unsafe = ["联网", "发给", "转发", "分享", "提醒", "记住", "同步", "导出", "授权", "codex",
                      "删除", "取消", "清空", "定位", "当前位置", "附近", "录音", "照片", "视频", "笔记", "路线"]
        guard !unsafe.contains(where: q.contains), let intent = TrailIntent.parse(phrase) else { return nil }
        if case .review(let recap) = intent {
            if case .history = recap.focus { return .review(recap) }
            return questions.contains(where: q.contains) ? .review(recap) : nil
        }
        if case .history(let history) = intent { return .history(history) }
        guard questions.contains(where: q.contains), case .show(let request) = intent else { return nil }
        switch request {
        case .savedCities: return .cities
        case .map(let filter) where !filter.nearby && filter.term.isEmpty &&
            (q.contains("收藏") || q.contains("想去") || q.contains("去过")):
            return .places(filter)
        default: return nil
        }
    }

    func answer(in snapshot: TrailSnapshot) -> DayReply {
        func sample(_ names: [String]) -> String {
            let list = names.prefix(3).map { name in
                String(name.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(24))
            }.joined(separator: "、")
            return list.isEmpty ? "" : "，\(list)" + (names.count > 3 ? "等" : "")
        }
        switch self {
        case .history(let query):
            return query.answer(in: snapshot)
        case .review(let query):
            guard query.window == snapshot.window else {
                return DayReply("没有取得指定日期的足迹，请重新查询。", allowAutomaticRead: false)
            }
            let caption = query.window.caption
            let link = FootprintRequest.review(query.window)
            switch query.focus {
            case .history(let query):
                let scoped = query.answer(in: snapshot)
                return DayReply(caption + "，" + scoped.text, allowAutomaticRead: scoped.allowAutomaticRead, trail: link)
            case .cities:
                let names = snapshot.cities.map(\.city.title)
                let body = names.isEmpty ? "没有找到城市到访记录。" : "有 \(names.count) 座城市的到访记录\(sample(names))。"
                return DayReply(caption + "，" + body, trail: link)
            case .places:
                let names = snapshot.spots.map(\.spot.name)
                let body = names.isEmpty ? "没有找到去过的收藏地点。" : "去过 \(names.count) 个收藏地点\(sample(names))。"
                return DayReply(caption + "，" + body, trail: link)
            case .summary:
                let count = snapshot.visitCount
                let body = count == 0 ? "没有找到到访记录。" :
                    "共 \(count) 条到访记录，涉及 \(snapshot.cities.count) 座城市、\(snapshot.spots.count) 个收藏地点。"
                return DayReply(caption + "，" + body, trail: link)
            }
        case .cities:
            let names = snapshot.cities.map(\.city.title)
            let body = names.isEmpty ? "还没有点亮过城市。" : "你点亮了 \(names.count) 座城市\(sample(names))。"
            return DayReply(body, trail: .savedCities)
        case .places(let filter):
            let rows = filter.apply(snapshot.spots, fix: nil, now: Date())
            let scope = [filter.city, filter.status == .all ? "" : filter.status.rawValue, filter.kind?.rawValue ?? ""]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            let context = scope.isEmpty ? "" : scope + "，"
            let names = rows.map(\.spot.name)
            let body = rows.isEmpty ? "没有找到匹配的收藏。" : "有 \(names.count) 个收藏地点\(sample(names))。"
            return DayReply(context + body, trail: .map(filter))
        }
    }
}

extension FootprintStore {
    func answer(_ query: SavedTrailQuery) throws -> DayReply {
        try Task.checkCancellation()
        let data: TrailSnapshot
        if case .review(let recap) = query { data = try visits(during: recap.window) }
        else { data = try snapshot() }
        try Task.checkCancellation()
        return query.answer(in: data)
    }
}
