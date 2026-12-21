import Foundation

/// A spoken lookup only reads the private collection. New location requests,
/// Apple Maps searches, edits and research still need an explicit user action.
enum SavedTrailQuery: Equatable, Sendable {
    case cities
    case places(TrailFilter)
    case history(VisitHistoryQuery)

    static func spoken(_ phrase: String, enabled: Bool) -> Self? {
        guard enabled, phrase.utf8.count <= 360, ResearchPrompt.parse(phrase) == nil,
              OfflineLookup.parse(phrase) == nil else { return nil }
        let q = phrase.trailSearchKey
        let questions = ["哪些", "几个", "几家", "几座", "多少", "有没有"]
        let unsafe = ["联网", "发给", "转发", "分享", "提醒", "记住", "同步", "导出", "授权", "codex",
                      "删除", "取消", "清空", "定位", "当前位置", "附近", "录音", "照片", "视频", "笔记", "路线"]
        guard !unsafe.contains(where: q.contains), let intent = TrailIntent.parse(phrase) else { return nil }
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
        let data = try snapshot()
        try Task.checkCancellation()
        return query.answer(in: data)
    }
}
