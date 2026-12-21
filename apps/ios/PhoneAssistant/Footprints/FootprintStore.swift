import Foundation
import SQLite3

/// A separate, local-only store. Nothing here enters the expense outbox,
/// the chat transcript, or the computer's memory index.
actor FootprintStore {
    static let shared = FootprintStore(root: URL.applicationSupportDirectory.appending(
        path: "PersonalFootprints", directoryHint: .isDirectory))
    nonisolated let root: URL
    private var opened: BookConnection?
    private struct Revision: Equatable {
        let local: Int64
        let external: Int64
    }
    private var cached: (revision: Revision, places: TrailSnapshot)?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let available: TripSpace.Capacity
    init(root: URL, capacity: @escaping TripSpace.Capacity = TripSpace.available) {
        self.root = root
        available = capacity
    }

    private static let schema = """
    PRAGMA journal_mode=WAL;
    PRAGMA secure_delete=ON;
    PRAGMA synchronous=FULL;
    PRAGMA foreign_keys=ON;
    CREATE TABLE IF NOT EXISTS spots(
        id TEXT PRIMARY KEY, revision INTEGER NOT NULL, stamp INTEGER NOT NULL,
        city TEXT, map_id TEXT UNIQUE, payload TEXT NOT NULL);
    CREATE INDEX IF NOT EXISTS spot_city ON spots(city,stamp DESC);
    CREATE TABLE IF NOT EXISTS notes(
        id TEXT PRIMARY KEY, spot TEXT REFERENCES spots(id) ON DELETE CASCADE,
        revision INTEGER NOT NULL, stamp INTEGER NOT NULL, visited INTEGER NOT NULL,
        city TEXT, count INTEGER NOT NULL, payload TEXT NOT NULL);
    CREATE INDEX IF NOT EXISTS note_place ON notes(spot,stamp DESC);
    CREATE INDEX IF NOT EXISTS note_city ON notes(city,stamp) WHERE visited=1;
    CREATE INDEX IF NOT EXISTS visit_period ON notes(stamp,spot) WHERE visited=1;
    CREATE TABLE IF NOT EXISTS assets(
        id TEXT PRIMARY KEY, note TEXT NOT NULL REFERENCES notes(id) ON DELETE CASCADE);
    CREATE INDEX IF NOT EXISTS asset_note ON assets(note);
    CREATE TABLE IF NOT EXISTS tombstones(id TEXT PRIMARY KEY);
    CREATE TABLE IF NOT EXISTS arrivals(id TEXT PRIMARY KEY, stamp INTEGER NOT NULL, city TEXT, payload TEXT NOT NULL);
    CREATE INDEX IF NOT EXISTS pending_city ON arrivals(city);
    CREATE TABLE IF NOT EXISTS decisions(id TEXT PRIMARY KEY, stamp INTEGER NOT NULL);
    CREATE TABLE IF NOT EXISTS suggestion_seen(id TEXT PRIMARY KEY, stamp INTEGER NOT NULL);
    """

    nonisolated private var media: URL { root.appending(path: "Assets", directoryHint: .isDirectory) }
    nonisolated func directory(_ id: UUID) -> URL {
        media.appending(path: id.uuidString, directoryHint: .isDirectory)
    }
    func close() { cached = nil; opened = nil }

    func db() throws -> BookConnection {
        if let opened { return opened }
        let conn = try BookConnection(url: root.appending(path: "trips.sqlite"), schema: Self.schema)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true,
                                                attributes: [.protectionKey: FileProtectionType.complete])
        // Only clean files with an unambiguous, transactionally consistent orphan state.
        try conn.write("BEGIN IMMEDIATE")
        do {
            let contents = try FileManager.default.contentsOfDirectory(at: media,
                includingPropertiesForKeys: [.isSymbolicLinkKey], options: [.skipsHiddenFiles])
            if !contents.isEmpty {
                let kept = Set(try conn.read("SELECT id FROM assets", []) { try string($0, 0) })
                for item in contents where !kept.contains(item.lastPathComponent) {
                    if let id = UUID(uuidString: item.lastPathComponent), id.uuidString == item.lastPathComponent {
                        try? FileManager.default.removeItem(at: item)
                    }
                }
            }
            try conn.write("COMMIT")
        } catch {
            try? conn.write("ROLLBACK")
            throw error
        }
        opened = conn
        return conn
    }

    func transaction<T>(_ body: (BookConnection) throws -> T) throws -> T {
        let conn = try db()
        try conn.write("BEGIN IMMEDIATE")
        do {
            let value = try body(conn)
            try conn.write("COMMIT")
            return value
        } catch {
            try? conn.write("ROLLBACK")
            throw error
        }
    }

    func string(_ row: OpaquePointer, _ index: Int32) throws -> String {
        guard let text = sqlite3_column_text(row, index) else { throw BookError.corrupt }
        return String(cString: text)
    }
    func decode<T: Decodable>(_ t: T.Type, _ row: OpaquePointer, _ index: Int32 = 0) throws -> T {
        guard let bytes = sqlite3_column_text(row, index) else { throw BookError.corrupt }
        let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, index)))
        guard let decoded = try? decoder.decode(t, from: data) else { throw BookError.corrupt }
        return decoded
    }
    func json<T: Encodable>(_ v: T) throws -> Field { .text(String(decoding: try encoder.encode(v), as: UTF8.self)) }
    func stamp(_ date: Date) -> Field {
        let ms = date.timeIntervalSince1970 * 1000
        return .number(ms.isFinite && abs(ms) < 1e17 ? Int64(ms.rounded()) : 0)
    }
    func savedSpot(_ id: UUID, _ conn: BookConnection) throws -> SavedSpot? {
        try conn.read("SELECT payload FROM spots WHERE id=?", [.text(id.uuidString)]) { try decode(SavedSpot.self, $0) }.first
    }
    private func oldNote(_ id: UUID, _ conn: BookConnection) throws -> TravelNote? {
        try conn.read("SELECT payload FROM notes WHERE id=?", [.text(id.uuidString)]) { try decode(TravelNote.self, $0) }.first
    }
    private func verify(_ id: UUID, current: Int?, expected: Int, _ conn: BookConnection) throws {
        if let current {
            guard current == expected, current > 0 else { throw TrailError.changed }
        } else {
            guard expected == 0, try conn.read("SELECT 1 FROM tombstones WHERE id=?", [.text(id.uuidString)],
                                                row: { _ in true }).isEmpty else { throw TrailError.changed }
        }
    }

    private func writeSpot(_ input: SavedSpot, _ conn: BookConnection) throws -> SavedSpot {
        var spot = input
        spot.name = spot.name.trailTrimmed
        guard spot.valid else { throw TrailError.invalid }
        let id = Field.text(spot.id.uuidString)
        let prior = try savedSpot(spot.id, conn)
        try verify(spot.id, current: prior?.revision, expected: spot.revision, conn)
        if let key = spot.mapID, try !conn.read("SELECT 1 FROM spots WHERE map_id=? AND id<>?",
                                                [.text(key), id], row: { _ in true }).isEmpty { throw TrailError.duplicate }
        spot.revision += 1
        let city = Field.text(spot.city?.id ?? "")
        try conn.write("""
            INSERT INTO spots(id,revision,stamp,city,map_id,payload) VALUES(?,?,?,NULLIF(?,''),NULLIF(?,''),?)
            ON CONFLICT(id) DO UPDATE SET revision=excluded.revision, city=excluded.city,
                map_id=excluded.map_id, payload=excluded.payload
            """, [id,.number(Int64(spot.revision)),stamp(spot.savedAt),city,.text(spot.mapID ?? ""),try json(spot)])
        if prior?.city?.id != spot.city?.id {
            try conn.write("UPDATE notes SET city=NULLIF(?,'') WHERE spot=?", [city,id])
            if let visitedCity = spot.city,
               try !conn.read("SELECT 1 FROM notes WHERE spot=? AND visited=1 LIMIT 1", [id],
                              row: { _ in true }).isEmpty {
                try settleVisit(city: visitedCity, at: Date(), in: conn)
            }
        }
        return spot
    }

    @discardableResult
    func saveSpot(_ value: SavedSpot, note: TravelNote? = nil, importing files: [ImportedAsset] = []) throws -> SavedSpot {
        guard note == nil || note?.spotID == value.id else { throw TrailError.invalid }
        guard note != nil || files.isEmpty else { throw TrailError.invalid }
        return try withFiles(files) { conn, replaced in
            let spot = try writeSpot(value, conn)
            if let note { _ = try writeNote(note, importing: files, replaced: &replaced, in: conn) }
            return spot
        }
    }

    @discardableResult
    func saveNote(_ note: TravelNote, importing files: [ImportedAsset] = []) throws -> TravelNote {
        try withFiles(files) { conn, replaced in
            try writeNote(note, importing: files, replaced: &replaced, in: conn)
        }
    }

    // Copy files before commit, keep the user's staged imports on failure, and
    // delete old originals only after COMMIT. Startup reconciles an interrupted write.
    private func withFiles<T>(_ files: [ImportedAsset],
                              body: (BookConnection, inout [UUID]) throws -> T) throws -> T {
        var installed = [UUID](), replaced = [UUID]()
        do {
            if !files.isEmpty {
                guard files.count <= 12, files.allSatisfy({ $0.asset.valid }) else { throw TrailError.invalid }
                _ = try db()
                try TripSpace.check(bytes: files.reduce(0) { $0 + $1.asset.bytes }, at: media, using: available)
            }
            let value = try transaction { conn in
                let fm = FileManager.default
                for file in files {
                    guard file.directory.lastPathComponent == file.id.uuidString,
                          file.directory.deletingLastPathComponent().standardizedFileURL.path == TripImport.staging.standardizedFileURL.path
                    else { throw TrailError.invalid }
                    let dest = directory(file.id)
                    guard !fm.fileExists(atPath: dest.path) else { throw TrailError.changed }
                    try fm.createDirectory(at: dest, withIntermediateDirectories: false, attributes: [.protectionKey: FileProtectionType.complete])
                    installed.append(file.id)
                    for input in [file.asset.url(in: file.directory), file.asset.thumbnail(in: file.directory)] {
                        let info = try input.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                        guard info.isRegularFile == true, info.isSymbolicLink != true, (info.fileSize ?? 0) > 0 else { throw TrailError.media }
                        try fm.copyItem(at: input, to: dest.appending(path: input.lastPathComponent))
                    }
                    guard try file.asset.url(in: dest).resourceValues(forKeys: [.fileSizeKey]).fileSize == file.asset.bytes else {
                        throw TrailError.media
                    }
                }
                return try body(conn, &replaced)
            }
            for id in replaced { try? FileManager.default.removeItem(at: directory(id)) }
            files.forEach { $0.discard() }
            return value
        } catch {
            for id in installed { try? FileManager.default.removeItem(at: directory(id)) }
            if (error as? CocoaError)?.code == .fileWriteOutOfSpace { throw TrailError.space }
            throw error
        }
    }

    @discardableResult
    func writeNote(_ input: TravelNote, importing: [ImportedAsset], replaced: inout [UUID],
                   in conn: BookConnection) throws -> TravelNote {
        var note = input
        guard note.valid, !note.visited || note.date <= Date().addingTimeInterval(10) else { throw TrailError.invalid }
        let prior = try oldNote(note.id, conn)
        try verify(note.id, current: prior?.revision, expected: note.revision, conn)
        if let prior, prior.spotID != note.spotID { throw TrailError.changed }
        let old = prior?.assets ?? []
        let added = note.assets.filter { !old.contains($0) }
        guard added == importing.map(\.asset) else { throw TrailError.media }
        replaced = old.filter { !note.assets.contains($0) }.map(\.id)
        var city = note.city
        if let sid = note.spotID {
            guard let spot = try savedSpot(sid, conn) else { throw TrailError.changed }
            city = spot.city
        }
        note.revision += 1
        // A fractional millisecond before midnight still belongs to the
        // original day. TravelNote.valid already bounds the absolute date.
        let occurred = Int64((note.date.timeIntervalSince1970 * 1000).rounded(.down))
        let id = Field.text(note.id.uuidString)
        try conn.write("""
            INSERT INTO notes(id,spot,revision,stamp,visited,city,count,payload)
            VALUES(?,NULLIF(?,''),?,?,?,NULLIF(?,''),?,?)
            ON CONFLICT(id) DO UPDATE SET revision=excluded.revision,stamp=excluded.stamp,
                visited=excluded.visited,city=excluded.city,count=excluded.count,payload=excluded.payload
            """, [id,.text(note.spotID?.uuidString ?? ""),.number(Int64(note.revision)),.number(occurred),
                  .number(note.visited ? 1 : 0),.text(city?.id ?? ""),.number(Int64(note.assets.count)),try json(note)])
        for key in replaced { try conn.write("DELETE FROM assets WHERE id=? AND note=?", [.text(key.uuidString),id]) }
        for item in added { try conn.write("INSERT INTO assets(id,note) VALUES(?,?)", [.text(item.id.uuidString),id]) }
        if note.visited, let city { try settleVisit(city: city, at: Date(), in: conn) }
        return note
    }

    func remove(spot: SavedSpot) throws {
        let ids = try transaction { conn -> [UUID] in
            guard let current = try savedSpot(spot.id, conn), current.revision == spot.revision else { throw TrailError.changed }
            let id = Field.text(spot.id.uuidString)
            let rows = try conn.read("SELECT payload FROM notes WHERE spot=?", [id]) { try decode(TravelNote.self, $0) }
            try conn.write("INSERT OR IGNORE INTO tombstones SELECT id FROM notes WHERE spot=?", [id])
            try conn.write("INSERT OR IGNORE INTO tombstones VALUES(?)", [id])
            try conn.write("DELETE FROM spots WHERE id=?", [id])
            return rows.flatMap { $0.assets.map(\.id) }
        }
        for id in ids { try? FileManager.default.removeItem(at: directory(id)) }
    }

    func remove(note: TravelNote) throws {
        let ids = try transaction { conn -> [UUID] in
            guard let current = try oldNote(note.id, conn), current.revision == note.revision else { throw TrailError.changed }
            let id = Field.text(note.id.uuidString)
            try conn.write("INSERT OR IGNORE INTO tombstones VALUES(?)", [id])
            try conn.write("DELETE FROM notes WHERE id=?", [id])
            return current.assets.map(\.id)
        }
        for id in ids { try? FileManager.default.removeItem(at: directory(id)) }
    }

    func notes(at spot: UUID) throws -> [TravelNote] {
        try db().read("SELECT payload FROM notes WHERE spot=? ORDER BY stamp DESC,id", [.text(spot.uuidString)]) {
            try decode(TravelNote.self, $0)
        }
    }

    func visits(in city: String) throws -> [TravelNote] {
        try db().read("SELECT payload FROM notes WHERE city=? AND visited=1 ORDER BY stamp DESC,id", [.text(city)]) {
            try decode(TravelNote.self, $0)
        }
    }

    // A snapshot must not mix rows from before and after a concurrent edit.
    // total_changes detects writes on this connection, data_version those on
    // other connections. Time-limited arrivals are always queried separately.
    func snapshot(refresh: Bool = false, now: Date = Date()) throws -> TrailSnapshot {
        let conn = try db()
        try conn.write("BEGIN DEFERRED")
        do {
            guard let version = try conn.read("PRAGMA data_version", [], row: { sqlite3_column_int64($0, 0) }).first
                else { throw TrailError.unavailable }
            let key = Revision(local: sqlite3_total_changes64(conn.db), external: version)
            let places: TrailSnapshot
            if !refresh, let cached, cached.revision == key {
                places = cached.places
            } else {
                places = try loadPlaces(conn)
            }
            let pending = try conn.read("SELECT payload FROM arrivals WHERE stamp>=? ORDER BY stamp DESC,id LIMIT 25",
                [stamp(now.addingTimeInterval(-ArrivalPolicy.maximumAge))]) { try decode(ArrivalEvidence.self, $0) }
            try conn.write("COMMIT")
            cached = (key, places)
            return TrailSnapshot(spots: places.spots, cities: places.cities, pending: pending)
        } catch {
            try? conn.write("ROLLBACK")
            cached = nil
            throw error
        }
    }

    // A filtered report must never populate the full-map cache, nor load
    // pending arrivals or unvisited bookmarks into a historical answer.
    func visits(during window: VisitWindow) throws -> TrailSnapshot {
        try Task.checkCancellation()
        let conn = try db()
        try conn.write("BEGIN DEFERRED")
        do {
            let data = try loadPlaces(conn, during: window)
            try Task.checkCancellation()
            try conn.write("COMMIT")
            return data
        } catch {
            try? conn.write("ROLLBACK")
            throw error
        }
    }

    private func loadPlaces(_ conn: BookConnection, during window: VisitWindow? = nil) throws -> TrailSnapshot {
        let bounds = window.map { [stamp($0.bounds.start), stamp($0.bounds.end)] } ?? []
        let range = window == nil ? "" : " AND stamp>=?1 AND stamp<?2"
        let visitRange = window == nil ? "" : " AND visited=1" + range
        let joinType = window == nil ? "LEFT JOIN" : "JOIN"
        let order = window == nil ? "s.stamp" : "t.lastvisit"
        let spots = try conn.read("""
            SELECT s.payload,COALESCE(t.visits,0),t.lastvisit,COALESCE(t.media,0),t.firstvisit
            FROM spots s \(joinType)
                (SELECT spot,SUM(visited) visits,MAX(CASE WHEN visited THEN stamp END) lastvisit,SUM(count) media,
                 MIN(CASE WHEN visited THEN stamp END) firstvisit
                FROM notes WHERE spot IS NOT NULL\(visitRange) GROUP BY spot) t ON t.spot=s.id
            ORDER BY \(order) DESC,s.id
            """, bounds) { row in
            try Task.checkCancellation()
            let s = try decode(SavedSpot.self, row)
            guard s.valid else { throw BookError.corrupt }
            let visits = Int(sqlite3_column_int64(row, 1))
            return SpotSummary(spot: s, visits: visits,
                 earliest: visits > 0 ? Date(timeIntervalSince1970: sqlite3_column_double(row, 4)/1000) : nil,
                 latest: visits > 0 ? Date(timeIntervalSince1970: sqlite3_column_double(row, 2)/1000) : nil,
                 mediaCount: Int(sqlite3_column_int64(row, 3)))
        }
        let cities = try conn.read("""
            WITH totals AS (
              SELECT city, MIN(stamp) first, MAX(stamp) recent, COUNT(*) visits FROM notes
              WHERE visited=1 AND city IS NOT NULL\(range) GROUP BY city)
            SELECT COALESCE(s.payload,n.payload),n.spot,t.first,t.recent,t.visits FROM totals t
            JOIN notes n ON n.id=(SELECT id FROM notes WHERE city=t.city AND visited=1\(range) ORDER BY stamp,id LIMIT 1)
            LEFT JOIN spots s ON s.id=n.spot ORDER BY t.recent DESC,t.city
            """, bounds) { row in
            try Task.checkCancellation()
            let city: TrailCity?, point: GeoPoint?
            if sqlite3_column_type(row, 1) == SQLITE_NULL {
                let note = try decode(TravelNote.self, row)
                city = note.city; point = note.point
            } else {
                let spot = try decode(SavedSpot.self, row)
                city = spot.city; point = spot.point
            }
            guard let city, let point, city.valid, point.valid else { throw BookError.corrupt }
            return CityStamp(city: city, point: point, first: Date(timeIntervalSince1970: sqlite3_column_double(row, 2)/1000),
                             last: Date(timeIntervalSince1970: sqlite3_column_double(row, 3)/1000),
                             count: Int(sqlite3_column_int64(row, 4)))
        }
        return TrailSnapshot(spots: spots, cities: cities, window: window)
    }
}
