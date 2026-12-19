import Foundation

// Speech recognizer callbacks replace the entire transcript. Only the portion
// after a sentence-initial wake word may enter a draft, even after a rewrite.
struct WakeWindow {
    private static let boundary = CharacterSet(charactersIn: "，。！？；、,.!?;\n")
    private static let punctuation = CharacterSet(charactersIn: "，。！？；、,.!?;:：").union(.whitespacesAndNewlines)
    private static let names = ["小管家", "嘿小管家", "你好小管家"]
    private(set) var candidate: String?

    mutating func receive(_ raw: String) -> String? {
        guard raw.utf8.count <= 8192 else { candidate = nil; return nil }
        var segment = raw.startIndex
        var answer: String?
        while segment < raw.endIndex {
            let next = raw.rangeOfCharacter(from: Self.boundary, range: segment..<raw.endIndex)
            let end = next?.lowerBound ?? raw.endIndex
            let start = raw[segment..<end].drop(while: \.isWhitespace)
            var marker = ""
            for (offset, ch) in start.prefix(12).enumerated() {
                if ch.isWhitespace { continue }
                marker.append(ch)
                if Self.names.contains(marker) {
                    let tail = raw[start.index(start.startIndex, offsetBy: offset + 1)...]
                    answer = tail.trimmingCharacters(in: Self.punctuation)
                    break
                }
                if marker.count >= 5 { break }
            }
            guard let next else { break }
            segment = next.upperBound
        }
        candidate = answer
        return answer
    }

    // Only read-only local queries may run without a Send gesture. Do not
    // reuse the general submit path, which could fall through to a paid chat.
    static func query(_ phrase: String, enabled: Bool) -> LocalCommand? {
        guard enabled, ResearchPrompt.parse(phrase) == nil, OfflineLookup.parse(phrase) == nil,
              let command = LocalCommand.parse(phrase) else { return nil }
        switch command {
        case .upcoming, .spending, .spendingReport, .activityReport: return command
        default: return nil
        }
    }
}
