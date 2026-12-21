import Foundation

/// Search results never carry a note, an address, or an attachment. A new
/// snapshot, a changed question or backgrounding invalidates the old result.
struct TrailNoteLookup: Equatable, Sendable {
    let phrase: String
    let snapshotID: UUID
    let window: VisitWindow?

    init?(_ text: String, in snapshot: TrailSnapshot, active: Bool) {
        let value = text.trailTrimmed
        guard active, !value.isEmpty else { return nil }
        phrase = value
        snapshotID = snapshot.id
        window = snapshot.window
    }

    struct Result: Equatable, Sendable {
        let request: TrailNoteLookup
        let spots: Set<UUID>
        var failed = false
    }

    func execute(in store: FootprintStore) async throws -> Result {
        try Task.checkCancellation()
        let matches = try await store.placesWithNote(containing: phrase, during: window)
        try Task.checkCancellation()
        return Result(request: self, spots: matches)
    }
}

/// Fast rejection only. In plain ASCII, unified Han and these punctuation
/// marks, folding and removing spaces cannot introduce a new digit or Han
/// character. Anything else (including full-width digits, combining marks,
/// emoji or compatibility ideographs) requires the original exact check.
struct TrailNoteMatcher {
    private static let complex: CharacterSet = {
        var ordinary = CharacterSet(charactersIn: "\u{00}"..."\u{7F}")
        ordinary.insert(charactersIn: "\u{4E00}"..."\u{9FFF}")
        ordinary.insert(charactersIn: "，。！？、；：（）《》「」　")
        return ordinary.inverted
    }()
    private let key: String
    private let possible: CharacterSet?

    init?(_ phrase: String) {
        key = phrase.trailSearchKey
        guard let last = key.last else { return nil }
        if let scalar = last.unicodeScalars.first, last.unicodeScalars.count == 1,
           (48...57).contains(scalar.value) || (0x4e00...0x9fff).contains(scalar.value) {
            var candidates = Self.complex
            candidates.insert(scalar)
            possible = candidates
        } else {
            possible = nil
        }
    }

    func matches(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        if let possible, text.rangeOfCharacter(from: possible) == nil { return false }
        return text.trailSearchKey.contains(key)
    }
}

extension FootprintStore {
    /// A local literal contains query. No text index or snippet is kept in
    /// memory after the row has been checked. The map uses only matching IDs.
    func placesWithNote(containing raw: String, during window: VisitWindow? = nil) throws -> Set<UUID> {
        try Task.checkCancellation()
        let term = raw.trailTrimmed
        guard !term.isEmpty else { return [] }
        guard term.legalTrailText(120) else { throw TrailError.invalid }
        guard let matcher = TrailNoteMatcher(term) else { return [] }
        var result = Set<UUID>()
        let bounds = window.map { [stamp($0.bounds.start), stamp($0.bounds.end)] } ?? []
        let query = "SELECT spot,json_extract(payload,'$.text') FROM notes WHERE spot IS NOT NULL" +
            (window == nil ? "" : " AND visited=1 AND stamp>=? AND stamp<?")
        _ = try db().read(query, bounds) { row in
            try Task.checkCancellation()
            let text = try string(row, 1)
            guard matcher.matches(text) else { return }
            guard let id = try UUID(uuidString: string(row, 0)) else { throw BookError.corrupt }
            result.insert(id)
        }
        try Task.checkCancellation()
        return result
    }
}
