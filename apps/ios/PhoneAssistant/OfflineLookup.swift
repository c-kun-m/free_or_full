import Foundation

/// Narrow, explicit intents. Misses stay on this device and never fall through
/// to a paid model. Use the original excerpt, not a synthesized assertion.
enum OfflineLookup: Equatable, Sendable {
    case memory(String), history(String)

    static func parse(_ text: String) -> Self? {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "：:,，。！？?!"))
        for lead in ["查聊天记录", "搜索聊天记录", "搜聊天记录", "查历史对话", "查聊天", "搜聊天", "上次聊到"] where s.hasPrefix(lead) {
            return .history(String(s.dropFirst(lead.count)).trimmingCharacters(in: separators))
        }
        for lead in ["查本机记忆", "查找记忆", "搜索记忆", "查看记忆", "查记忆", "搜记忆", "你还记得我的", "你记得我的", "你还记得我", "你记得我"] where s.hasPrefix(lead) {
            var term = String(s.dropFirst(lead.count)).trimmingCharacters(in: separators)
            if lead.hasPrefix("你") {
                for suffix in ["是什么吗", "是什么", "是多少", "吗", "么"] where term.hasSuffix(suffix) {
                    term.removeLast(suffix.count)
                    break
                }
            }
            return .memory(term)
        }
        return nil
    }

    func result(entries: [MemoryEntry]?, chats: [ChatTurnRecord]) -> DayReply {
        let query: String
        let candidates: [(String, [String], Int)]
        let label: String
        switch self {
        case .memory(let q):
            query = q
            guard let entries else {
                return reply("未开启离线记忆。可以在「记忆」里选择保留本机副本。这个问题没有发到电脑。")
            }
            label = "本机记忆副本"
            candidates = entries.prefix(50).filter(\.offlineAllowed).map { item in
                let p = item.profile
                let fields = (p?.tags ?? []) + [p?.topic, p?.value].compactMap { $0 }
                return (item.text, fields, (p?.pinned == true ? 4 : 0) + (p?.importance ?? 1))
            }
        case .history(let q):
            query = q
            label = "本机聊天记录"
            candidates = chats.prefix(100).filter { $0.status == "succeeded" }.map { item in
                (item.prompt + " · " + item.output, [], 0)
            }
        }
        let keys = query.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard query.count <= 80, keys.count <= 8 else { return reply("请用简短的关键词查找，本次未联网。") }
        let search = keys.map { key in
            (key, String.CompareOptions.literal.union(key.uppercased() == key ? [] : .caseInsensitive))
        }
        var matches: [(text: String, score: Int, position: Int)] = []
        var seen = Set<String>()
        for (i, item) in candidates.enumerated() {
            var strength = 0
            var anchor: String.Index?
            for (key, options) in search {
                if let hit = item.0.range(of: key, options: options) {
                    strength += 10
                    if anchor == nil { anchor = hit.lowerBound }
                } else if item.1.contains(where: { $0.localizedCaseInsensitiveContains(key) }) {
                    strength += 8
                } else {
                    strength = -1
                    break
                }
            }
            guard strength >= 0 else { continue }
            let start = item.0.index(anchor ?? item.0.startIndex, offsetBy: -18, limitedBy: item.0.startIndex) ?? item.0.startIndex
            let clip = item.0[start...].prefix(86)
            let snippet = (start == item.0.startIndex ? "" : "…") + clip + (clip.endIndex == item.0.endIndex ? "" : "…")
            guard seen.insert(snippet).inserted else { continue }
            matches.append((snippet, strength + item.2, i))
        }
        matches.sort { $0.score == $1.score ? $0.position < $1.position : $0.score > $1.score }
        guard !matches.isEmpty else {
            return reply("\(label)里暂时没有匹配内容。可以换个关键词，或连接电脑后到「记忆」搜索更多。")
        }
        let lines = matches.prefix(3).map { "· " + $0.text }.joined(separator: "\n")
        return reply("\(label) · \(matches.count) 条匹配，最多显示 3 条\n" + lines)
    }

    nonisolated func search(entries: [MemoryEntry]?, chats: [ChatTurnRecord]) async -> DayReply {
        result(entries: entries, chats: chats)
    }

    private func reply(_ message: String) -> DayReply { DayReply(message, allowAutomaticRead: false) }
}
