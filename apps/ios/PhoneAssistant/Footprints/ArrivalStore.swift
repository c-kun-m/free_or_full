import Foundation
import SQLite3

extension FootprintStore {
    // The longest re-offer window is seven days. Retain one day's margin
    // for reminders first offered close to the seven-day eligibility limit.
    private static let receiptAge: TimeInterval = 8 * 86_400

    /// Apply expiry even if no new location or suggestion ever arrives.
    func expireEvidence(now: Date = Date()) throws {
        try transaction { conn in
            try conn.write("DELETE FROM arrivals WHERE stamp<?", [stamp(now.addingTimeInterval(-ArrivalPolicy.maximumAge))])
            try conn.write("DELETE FROM decisions WHERE stamp<?", [stamp(now.addingTimeInterval(-7 * 86_400))])
            try conn.write("DELETE FROM suggestion_seen WHERE stamp<?", [stamp(now.addingTimeInterval(-Self.receiptAge))])
        }
    }

    private func decided(_ key: String, _ conn: BookConnection) throws -> Date? {
        try conn.read("SELECT stamp FROM decisions WHERE id=?", [.text(key)]) { row in
            Date(timeIntervalSince1970: sqlite3_column_double(row, 0)/1000)
        }.first
    }

    private func closeArrival(_ id: String, at now: Date, _ conn: BookConnection) throws {
        try conn.write("INSERT OR REPLACE INTO decisions VALUES(?,?)", [.text(id),stamp(now)])
        try conn.write("DELETE FROM arrivals WHERE id=?", [.text(id)])
    }

    func settle(city: String, at now: Date, in conn: BookConnection) throws {
        try conn.write("INSERT OR REPLACE INTO decisions SELECT id,? FROM arrivals WHERE city=?",
                       [stamp(now),.text(city)])
        try conn.write("DELETE FROM arrivals WHERE city=?", [.text(city)])
    }

    private enum RegionalMatch { case none, nearby, ambiguous }

    // Newer MapKit may omit the province that a user entered manually.
    // Compare keys without rewriting user data. Never merge two explicit
    // regions. A distant name match is a reason to ask, not to auto-check in.
    private func regionalMatch(_ evidence: ArrivalEvidence, in conn: BookConnection) throws -> RegionalMatch {
        guard let city = evidence.city else { return .none }
        let keys: [String]
        if city.province.isEmpty {
            let prefix = city.country.lowercased() + "|"
            let suffix = "|" + city.title.trailSearchKey
            keys = try conn.read("""
                SELECT DISTINCT city FROM notes WHERE visited=1 AND city IS NOT NULL
                    AND city<>? AND substr(city,1,3)=? AND substr(city,-length(?))=? LIMIT 2
                """, [.text(city.id), .text(prefix), .text(suffix), .text(suffix)]) { try string($0, 0) }
        } else {
            keys = [TrailCity(city.name, country: city.country).id]
        }
        guard let key = keys.first else { return .none }
        guard keys.count == 1 else { return .ambiguous }
        let locations: [GeoPoint] = try conn.read("""
            SELECT COALESCE(s.payload,n.payload), n.spot FROM notes n
            LEFT JOIN spots s ON s.id=n.spot
            WHERE n.visited=1 AND n.city=? ORDER BY n.stamp DESC LIMIT 1
            """, [.text(key)]) { row in
                if sqlite3_column_type(row, 1) != SQLITE_NULL {
                    return try decode(SavedSpot.self, row).point
                }
                guard let p = try decode(TravelNote.self, row).point else { throw BookError.corrupt }
                return p
            }
        guard let point = locations.first else { return .none }
        return evidence.point.meters(to: point) + evidence.accuracy <= 25_000 ? .nearby : .ambiguous
    }

    // Called after saving a visit, within the same transaction. A card that
    // was open in another scene must not be confirmable a second time.
    func settleVisit(city: TrailCity, at now: Date, in conn: BookConnection) throws {
        try settle(city: city.id, at: now, in: conn)
        let others = try conn.read("SELECT payload FROM arrivals WHERE city IS NOT NULL", []) {
            try decode(ArrivalEvidence.self, $0)
        }
        for prior in others {
            guard let candidate = prior.city, candidate.country == city.country,
                  candidate.title.trailSearchKey == city.title.trailSearchKey,
                  candidate.province.isEmpty != city.province.isEmpty,
                  try regionalMatch(prior, in: conn) == .nearby else { continue }
            try closeArrival(prior.id, at: now, conn)
        }
    }

    func previous(_ id: String, _ conn: BookConnection) throws -> ArrivalEvidence? {
        try conn.read("SELECT payload FROM arrivals WHERE id=?", [.text(id)]) { try decode(ArrivalEvidence.self, $0) }.first
    }

    @discardableResult
    func consider(_ raw: ArrivalEvidence, now: Date = Date(), mode: CityMode,
                  backgroundAllowed: Bool) throws -> ArrivalDecision {
        try Task.checkCancellation()
        guard raw.valid, mode != .manual, raw.source == .foreground || backgroundAllowed else { return .skip }
        return try transaction { conn in
            try conn.write("DELETE FROM arrivals WHERE stamp<?", [stamp(now.addingTimeInterval(-ArrivalPolicy.maximumAge))])
            try conn.write("DELETE FROM decisions WHERE stamp<?", [stamp(now.addingTimeInterval(-7 * 86_400))])
            guard try decided(raw.id, conn) == nil else { return .skip }
            var evidence = raw
            // A short departure has no city because it deliberately bypasses
            // geocoding. It still invalidates the earlier arrival and any replay.
            if raw.source == .visit, let seconds = raw.duration, seconds < ArrivalPolicy.minimumStop,
               raw.observed <= now.addingTimeInterval(5) {
                try closeArrival(raw.id, at: now, conn)
                return .skip
            }
            if let old = try previous(raw.id, conn) {
                if old.departure != nil && raw.departure == nil { return .skip }
                if let a = old.city, let b = raw.city, a.id != b.id { evidence.uncertain = true }
                if raw.source == .visit, old.point.meters(to: raw.point) > max(250, old.accuracy + raw.accuracy) {
                    evidence.uncertain = true
                }
                if old.uncertain { evidence.uncertain = true }
                if old.city != nil && raw.city == nil { return .skip }
            }
            var outcome = ArrivalPolicy.decide(evidence, now: now, mode: mode, backgroundAllowed: backgroundAllowed)
            if let city = evidence.city {
                let lit = try !conn.read("SELECT 1 FROM notes WHERE visited=1 AND city=? LIMIT 1",
                                         [.text(city.id)], row: { _ in true }).isEmpty
                let muted = try decided("ignore-" + city.id, conn).map { now.timeIntervalSince($0) < 86_400 } ?? false
                let match = lit || muted ? .none : try regionalMatch(evidence, in: conn)
                if match == .ambiguous && (outcome == .light || outcome == .ask) {
                    evidence.uncertain = true
                    outcome = .ask
                }
                if lit || muted || match == .nearby {
                    // A refined departure may replace an earlier, wrong city.
                    // Never leave the old card available for confirmation.
                    if evidence.source == .visit && evidence.departure != nil {
                        try closeArrival(evidence.id, at: now, conn)
                    }
                    outcome = .skip
                }
            }
            try Task.checkCancellation()
            switch outcome {
            case .skip: break
            case .resolve, .ask:
                if let city = evidence.city {
                    // A fresh foreground fix must not replace a pending system
                    // visit, whose departure may still provide stronger evidence.
                    let pending = try conn.read("SELECT payload FROM arrivals WHERE city=? AND id<>?",
                        [.text(city.id), .text(evidence.id)]) { try decode(ArrivalEvidence.self, $0) }
                    if !pending.isEmpty && evidence.source == .foreground { return .skip }
                    for prior in pending { try closeArrival(prior.id, at: now, conn) }
                }
                try conn.write("INSERT OR REPLACE INTO arrivals VALUES(?,?,NULLIF(?,''),?)",
                               [.text(evidence.id),stamp(evidence.observed),.text(evidence.city?.id ?? ""),try json(evidence)])
                try conn.write("DELETE FROM arrivals WHERE id IN (SELECT id FROM arrivals ORDER BY stamp DESC LIMIT -1 OFFSET 25)")
            case .light:
                guard let city = evidence.city else { throw TrailError.unknownCity }
                var replaced = [UUID]()
                let visit = TravelNote(date: evidence.arrival, city: city, point: evidence.point, origin: .automatic)
                try writeNote(visit, importing: [], replaced: &replaced, in: conn)
                try closeArrival(evidence.id, at: now, conn)
            }
            try Task.checkCancellation()
            return outcome
        }
    }

    func confirm(_ evidence: ArrivalEvidence, as city: TrailCity, date: Date, now: Date = Date()) throws {
        try transaction { conn in
            guard let actual = try previous(evidence.id, conn), actual == evidence,
                  now.timeIntervalSince(actual.observed) <= ArrivalPolicy.maximumAge,
                  date <= now.addingTimeInterval(5) else { throw TrailError.expired }
            guard try conn.read("SELECT 1 FROM notes WHERE city=? AND visited=1 LIMIT 1", [.text(city.id)],
                                row: { _ in true }).isEmpty else { throw TrailError.changed }
            var replaced = [UUID]()
            let visit = TravelNote(date: date, city: city, point: actual.point, origin: .confirmed)
            try writeNote(visit, importing: [], replaced: &replaced, in: conn)
            try closeArrival(actual.id, at: now, conn)
        }
    }

    func dismiss(_ evidence: ArrivalEvidence, now: Date = Date()) throws {
        try transaction { conn in
            guard let current = try previous(evidence.id, conn), current == evidence else { throw TrailError.expired }
            if let city = current.city {
                try settle(city: city.id, at: now, in: conn)
                try conn.write("INSERT OR REPLACE INTO decisions VALUES(?,?)", [.text("ignore-" + city.id),stamp(now)])
            }
            try closeArrival(current.id, at: now, conn)
        }
    }

    func clearArrivals(onlyVisits: Bool = false) throws {
        try transaction { conn in
            // Foreground event IDs contain a city key. Clear derived receipt
            // keys together with unconfirmed evidence, never saved history.
            try conn.write(onlyVisits ? "DELETE FROM arrivals WHERE id LIKE 'v%'" : "DELETE FROM arrivals")
            try conn.write(onlyVisits ? "DELETE FROM decisions WHERE id LIKE 'v%'" : "DELETE FROM decisions")
            try conn.write("DELETE FROM suggestion_seen WHERE id LIKE ?", [.text(onlyVisits ? "city-v%" : "city-%")])
        }
    }

    func hasReminder(_ key: String, after since: Date) throws -> Bool {
        try !db().read("SELECT 1 FROM suggestion_seen WHERE id=? AND stamp>=?", [.text(key),stamp(since)],
                       row: { _ in true }).isEmpty
    }

    /// Test and record the delivery in one transaction, including across two scenes.
    func claimReminder(_ key: String, since: Date, now: Date) throws -> Bool {
        try transaction { try claimReminder(key, since: since, now: now, in: $0) }
    }

    func claimReminder(_ key: String, since: Date, now: Date, in conn: BookConnection) throws -> Bool {
        guard try !hasReminder(key, after: since) else { return false }
        try conn.write("INSERT OR REPLACE INTO suggestion_seen VALUES(?,?)", [.text(key),stamp(now)])
        try conn.write("DELETE FROM suggestion_seen WHERE stamp<?", [stamp(now.addingTimeInterval(-Self.receiptAge))])
        return true
    }
}
