import Foundation

struct SpeechUpdate: Equatable, Sendable {
    let id: String
    let status: String
    let version: Int
    let text: String
}

// Each update contains a complete snapshot, not a delta. Only commit complete
// sentences. A rewrite of already spoken text ends this narration.
struct SpeechFlow {
    enum Action: Equatable { case wait, stop, say(String) }
    private(set) var id: String?
    private var committed = ""
    private var version = -1
    private var ended = false
    private static let limit = 2400

    mutating func interrupt() { ended = true }

    mutating func consume(_ update: SpeechUpdate) -> Action {
        if update.id != id {
            self = SpeechFlow()
            id = update.id
        }
        guard !ended, update.version > version else { return .wait }
        version = update.version
        let final = update.status == "succeeded"
        guard final || update.status == "running", update.text.hasPrefix(committed) else {
            ended = true
            return .stop
        }
        let suffix = update.text.dropFirst(committed.count).prefix(Self.limit - committed.count)
        let full = suffix.count + committed.count == Self.limit
        ended = final || full
        var count = 0
        var boundary = 0
        for ch in suffix {
            count += 1
            if "。？！?!\n…".contains(ch) || count - boundary >= 100 { boundary = count }
        }
        let delta = suffix.prefix(ended ? count : boundary)
        committed += delta
        let phrase = delta.trimmingCharacters(in: .whitespacesAndNewlines)
        return phrase.isEmpty ? .wait : .say(phrase)
    }
}

// Filter partial acoustic echo after system voice processing. Purely local,
// deterministic and conservative. Never submit recognized words automatically.
struct InterruptionGate {
    private var spoken = ""
    private var hypothesis = ""
    private var echo = ""
    private var prefix = ""
    private(set) var interrupted = false
    private static let commands = ["小管家", "先停一下", "停一下", "别说了", "等一下", "暂停", "先停", "打住", "停下", "停止", "stop"]
    private static func normalize(_ message: String) -> String {
        message.lowercased().filter { $0.isLetter || $0.isNumber }
    }
    mutating func playback(_ message: String) {
        spoken = String((spoken + Self.normalize(String(message.prefix(2400)))).suffix(4800))
    }
    // nil means remain silent. An empty string means stop and wait for words.
    mutating func receive(_ message: String, final: Bool, audible: Bool) -> String? {
        let raw = String(message.prefix(2048))
        let input = Self.normalize(raw)
        guard !input.isEmpty else { return nil }
        if !interrupted {
            guard audible else { return nil }
            if spoken.contains(input) { echo = input; hypothesis = ""; return nil }
            var skip = input.hasPrefix(echo) ? echo : ""
            let words = String(input.dropFirst(skip.count))
            if words.isEmpty || spoken.contains(words) { echo = input; hypothesis = ""; return nil }
            if let trigger = Self.commands.first(where: { words.hasPrefix($0) && !spoken.contains($0) }) {
                skip += trigger
            } else {
                guard words.count >= (final ? 2 : 3) else { return nil }
                let stable = !hypothesis.isEmpty && words.commonPrefix(with: hypothesis).count >= 3
                hypothesis = words
                guard stable || final else { return nil }
            }
            interrupted = true
            prefix = skip
        }
        guard input.hasPrefix(prefix) else {
            // Recognizer may restart its transcript at the new utterance.
            if spoken.contains(input) { return nil }
            return raw
        }
        var remaining = prefix.count
        let body = raw.drop(while: { ch in
            if remaining > 0 { if ch.isLetter || ch.isNumber { remaining -= 1 }; return true }
            return ch.isPunctuation || ch.isWhitespace
        })
        return String(body)
    }
}

struct CapturedWords: Equatable {
    let session: Int
    let text: String
}
