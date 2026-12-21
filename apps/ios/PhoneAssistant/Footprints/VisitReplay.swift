import Foundation

/// Coordinates the two halves of system visits while the phone is unlocked.
/// A failed city lookup must not turn an incomplete trip into an automatic visit.
@MainActor
enum VisitReplay {
    struct Result {
        var hasWork = false
        var waitingForMaps = false
        var lastLit: TrailCity?
    }

    static func process(inbox: VisitBuffer, store: FootprintStore, preferences: FootprintPreferences,
                        now: () -> Date = Date.init,
                        authorized: () -> Bool,
                        resolve: (GeoPoint) async throws -> TrailCity?) async throws -> Result {
        var result = Result()
        guard preferences.monitorVisits, preferences.mode != .manual,
              let since = preferences.since, authorized() else { return result }
        try Task.checkCancellation()
        let waiting = try await inbox.load(at: now())
        result.hasWork = !waiting.isEmpty
        var blocked = Set<String>()
        var cities = [GeoPoint: TrailCity]()
        // When both parts arrived while locked, a known short stop needs
        // neither an online lookup nor an intermediate confirmation card.
        let short = Set(waiting.compactMap { item -> String? in
            guard let duration = item.evidence.duration, duration < ArrivalPolicy.minimumStop else { return nil }
            return item.evidence.id
        })
        for item in waiting {
            try Task.checkCancellation()
            guard authorized() else { return result }
            var event = item.evidence
            guard event.arrival >= since, !short.contains(event.id) || event.duration != nil else {
                try await inbox.remove(item.id)
                continue
            }
            guard !blocked.contains(event.id) else { continue }
            let automatic = preferences.mode == .automatic &&
                preferences.automaticFrom.map { event.arrival >= $0 } == true
            let mode: CityMode = automatic ? .automatic : .confirm
            if ArrivalPolicy.decide(event, now: now(), mode: mode, backgroundAllowed: true) == .resolve {
                if let known = cities[event.point] {
                    event.city = known
                } else {
                    let resolved = try? await resolve(event.point)
                    try Task.checkCancellation()
                    guard authorized() else { return result }
                    guard let city = resolved, city.valid else {
                        result.waitingForMaps = true
                        blocked.insert(event.id)
                        continue
                    }
                    cities[event.point] = city
                    event.city = city
                }
            }
            try Task.checkCancellation()
            guard authorized() else { return result }
            let decision = try await store.consider(event, now: now(), mode: mode, backgroundAllowed: true)
            if decision == .light { result.lastLit = event.city }
            if decision != .resolve { try await inbox.remove(item.id) }
        }
        return result
    }
}
