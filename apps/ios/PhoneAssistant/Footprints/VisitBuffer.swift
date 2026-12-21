import Foundation

// A bounded inbox for system events delivered while the full-protection
// SQLite store is unavailable. No tracks, notes, place names or media here.
actor VisitBuffer {
    static let shared = VisitBuffer(root: URL.applicationSupportDirectory.appending(
        path: "RecentSystemVisits", directoryHint: .isDirectory))
    let root: URL
    init(root: URL) { self.root = root }

    private func paths() throws -> [URL] {
        let fm = FileManager.default
        if !fm.fileExists(atPath: root.path) { return [] }
        return try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "visit" && UUID(uuidString: $0.deletingPathExtension().lastPathComponent) != nil }
    }
    struct Envelope: Sendable, Codable {
        let id: UUID
        let evidence: ArrivalEvidence
    }
    private func address(_ id: UUID) -> URL { root.appending(path: id.uuidString + ".visit") }
    func load(at now: Date = Date()) throws -> [Envelope] {
        var valid = [Envelope]()
        for url in try paths() {
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard info.isSymbolicLink != true, info.isRegularFile == true, (1...8_192).contains(info.fileSize ?? 0) else {
                if info.isRegularFile == true || info.isSymbolicLink == true { try FileManager.default.removeItem(at: url) }
                continue
            }
            let bytes = try Data(contentsOf: url)
            guard let item = try? JSONDecoder().decode(Envelope.self, from: bytes),
                  url.lastPathComponent == address(item.id).lastPathComponent, item.evidence.valid,
                  item.evidence.source == .visit, item.evidence.city == nil,
                  item.evidence.observed <= now.addingTimeInterval(5),
                  now.timeIntervalSince(item.evidence.observed) <= ArrivalPolicy.maximumAge else {
                try FileManager.default.removeItem(at: url)
                continue
            }
            valid.append(item)
        }
        return valid.sorted { $0.evidence.observed < $1.evidence.observed }
    }

    func enqueue(_ event: ArrivalEvidence, at now: Date = Date()) throws {
        guard event.source == .visit, event.city == nil, event.valid,
              event.observed <= now.addingTimeInterval(5), now.timeIntervalSince(event.observed) <= ArrivalPolicy.maximumAge
        else { return }
        var dir = root
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try dir.setResourceValues(attributes)
        let existing = try load(at: now)
        if existing.contains(where: { $0.evidence == event }) { return }
        if existing.count >= 24, event.observed < existing[existing.count - 24].evidence.observed { return }
        let item = Envelope(id: UUID(), evidence: event)
        try JSONEncoder().encode(item).write(to: address(item.id),
                                            options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        for old in existing.prefix(max(0, existing.count - 23)) { try remove(old.id) }
    }

    func remove(_ id: UUID) throws {
        let url = address(id)
        if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
    }
    func clear() throws {
        for url in try paths() { try FileManager.default.removeItem(at: url) }
    }
}
