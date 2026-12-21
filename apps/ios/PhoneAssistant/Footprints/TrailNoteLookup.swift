import Foundation

/// Search results never carry a note, an address, or an attachment. A new
/// snapshot, a changed question or backgrounding invalidates the old result.
struct TrailNoteLookup: Equatable, Sendable {
    let phrase: String
    let snapshotID: UUID

    init?(_ text: String, in snapshot: TrailSnapshot, active: Bool) {
        let value = text.trailTrimmed
        guard active, !value.isEmpty else { return nil }
        phrase = value
        snapshotID = snapshot.id
    }

    struct Result: Equatable, Sendable {
        let request: TrailNoteLookup
        let spots: Set<UUID>
        var failed = false
    }

    func execute(in store: FootprintStore) async throws -> Result {
        try Task.checkCancellation()
        let matches = try await store.placesWithNote(containing: phrase)
        try Task.checkCancellation()
        return Result(request: self, spots: matches)
    }
}

extension FootprintStore {
    /// A local literal contains query. No text index or snippet is kept in
    /// memory after the row has been checked. The map uses only matching IDs.
    func placesWithNote(containing raw: String) throws -> Set<UUID> {
        try Task.checkCancellation()
        let term = raw.trailTrimmed
        guard !term.isEmpty else { return [] }
        guard term.legalTrailText(120) else { throw TrailError.invalid }
        let needle = term.trailSearchKey
        guard !needle.isEmpty else { return [] }
        var result = Set<UUID>()
        _ = try db().read("SELECT spot,json_extract(payload,'$.text') FROM notes WHERE spot IS NOT NULL", []) { row in
            try Task.checkCancellation()
            let text = try string(row, 1)
            guard !text.isEmpty, text.trailSearchKey.contains(needle) else { return }
            guard let id = try UUID(uuidString: string(row, 0)) else { throw BookError.corrupt }
            result.insert(id)
        }
        try Task.checkCancellation()
        return result
    }
}
