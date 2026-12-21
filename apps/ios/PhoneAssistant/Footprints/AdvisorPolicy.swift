import Foundation
import CryptoKit

struct NearbyIdea: Equatable, Sendable {
    let place: SavedSpot
    let meters: Double
    let observedAt: Date
    var id: String { "near-" + place.id.uuidString }
}

struct ResearchNotice: Decodable, Identifiable, Equatable, Sendable {
    let id, title: String
    let priority, step: Int
    let finished_ms, expires_ms: Int64

    var date: Date { Date(timeIntervalSince1970: Double(finished_ms)/1_000) }
    var expiry: Date { Date(timeIntervalSince1970: Double(expires_ms)/1_000) }

    func eligible(now: Date, from start: Date) -> Bool {
        (1...5).contains(step) && (0...2).contains(priority) &&
            !id.isEmpty && id.count <= 100 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") } &&
            title.legalTrailText(240, required: true) &&
            date >= start && date <= now && now.timeIntervalSince(date) <= 7 * 86_400 && expiry > now
    }

    func matches(_ goal: StewardGoal) -> Bool {
        guard let current = ResearchNotice.from(goal) else { return false }
        return self == current && goal.steps.last?.result?.trailTrimmed.isEmpty == false
    }
    static func from(_ goal: StewardGoal) -> Self? {
        guard goal.state == "done", goal.method != "checklist", (goal.origin ?? "").isEmpty,
              goal.completed == goal.steps.count, let last = goal.steps.last, last.state == "done",
              last.number == goal.completed, let finished = last.finished_ms else { return nil }
        return Self(id: goal.id, title: goal.title, priority: goal.priority, step: last.number,
                    finished_ms: finished, expires_ms: goal.expires_ms)
    }
    func receipt(in binding: String) -> String {
        let key = "\(binding)|\(id)|\(step)|\(finished_ms)"
        return "goal-" + SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

extension GoalService {
    func notices() async throws -> [ResearchNotice] {
        try await api.get("v2/goals/results", as: [ResearchNotice].self)
    }
}

enum AdvisorPolicy {
    static let afterStart: TimeInterval = 15 * 60
    static let dailyKey = "nearby-daily"

    static func canAsk(_ settings: FootprintPreferences, now: Date, entries: [AgendaItem]?,
                       calendar: Calendar = BookPeriod.calendar) -> Bool {
        availableUntil(settings, now: now, entries: entries, calendar: calendar) != nil
    }

    /// A card shown right before a meeting's quiet window must disappear
    /// when that window starts, even if the user never leaves the screen.
    static func availableUntil(_ settings: FootprintPreferences, now: Date, entries: [AgendaItem]?,
                               calendar: Calendar = BookPeriod.calendar) -> Date? {
        guard settings.maySuggest(at: now, calendar: calendar), let entries, entries.count < 1_000,
              (15...120).contains(settings.freeMinutes),
              let day = calendar.dateInterval(of: .day, for: now) else { return nil }
        var end = day.end
        if settings.endHour < 24 {
            guard let quiet = calendar.date(bySettingHour: settings.endHour, minute: 0, second: 0, of: now)
                else { return nil }
            end = min(end, quiet)
        }
        let lead = Double(settings.freeMinutes * 60)
        // Account for a recently started reminder as well. There is no
        // meeting-end data in AgendaItem, so never promise an open time slot.
        let from = now.addingTimeInterval(-afterStart)
        for item in entries where item.active {
            guard item.valid else { return nil }
            if let next = item.next(after: from, calendar: calendar) {
                end = min(end, next.addingTimeInterval(-lead))
                if end <= now { return nil }
            }
        }
        return end > now ? end : nil
    }

    static func nearby(settings: FootprintPreferences, now: Date, approved: Bool, sample: LocationSample?,
                       entries: [AgendaItem]?, spots: [SpotSummary], recentlySkipped: Set<UUID> = [],
                       calendar: Calendar = BookPeriod.calendar) -> [NearbyIdea] {
        guard approved, settings.nearbyAdvice, (200...2_000).contains(settings.radius),
              let sample, sample.usable(at: now), canAsk(settings, now: now, entries: entries, calendar: calendar)
        else { return [] }
        var choices = [NearbyIdea]()
        for row in spots where !row.visited && !row.spot.muted && !recentlySkipped.contains(row.id) {
            let spot = row.spot
            guard spot.valid, spot.savedAt <= now else { continue }
            let meters = sample.point.meters(to: spot.point)
            // Keep a margin for the current reading's reported uncertainty.
            if meters + sample.accuracy <= Double(settings.radius) {
                choices.append(NearbyIdea(place: spot, meters: meters, observedAt: sample.date))
            }
        }
        return choices.sorted { left, right in
            if left.meters != right.meters { return left.meters < right.meters }
            if left.place.savedAt != right.place.savedAt { return left.place.savedAt < right.place.savedAt }
            return left.place.id.uuidString < right.place.id.uuidString
        }
    }

    static func research(_ candidates: [ResearchNotice], settings: FootprintPreferences, binding: String?,
                         now: Date, entries: [AgendaItem]?, calendar: Calendar = BookPeriod.calendar) -> [ResearchNotice] {
        guard settings.researchAdvice, let binding, !binding.isEmpty, settings.researchBinding == binding,
              let since = settings.activeAt, canAsk(settings, now: now, entries: entries, calendar: calendar) else { return [] }
        return candidates.filter { $0.eligible(now: now, from: since) }.sorted { a,b in
            if a.priority != b.priority { return a.priority > b.priority }
            if a.finished_ms != b.finished_ms { return a.finished_ms > b.finished_ms }
            return a.id < b.id
        }
    }
}

extension FootprintStore {
    func nextNearby(_ ideas: [NearbyIdea], now: Date, calendar: Calendar = BookPeriod.calendar) throws -> NearbyIdea? {
        let start = calendar.startOfDay(for: now)
        if try hasReminder(AdvisorPolicy.dailyKey, after: start) { return nil }
        for idea in ideas {
            if try hasReminder(idea.id, after: now.addingTimeInterval(-7 * 86400)) { continue }
            let id = Field.text(idea.place.id.uuidString)
            let client = try db()
            guard let current = try savedSpot(idea.place.id, client), current == idea.place,
                  !current.muted, try client.read("SELECT 1 FROM notes WHERE spot=? AND visited=1 LIMIT 1",
                        [id], row: { _ in true }).isEmpty else { continue }
            return idea
        }
        return nil
    }
    func nextResult(_ notices: [ResearchNotice], binding: String) throws -> ResearchNotice? {
        for notice in notices {
            let key = notice.receipt(in: binding)
            if try !hasReminder(key, after: .distantPast) && !hasReminder("offered-" + key, after: .distantPast) {
                return notice
            }
        }
        return nil
    }
    func noteViewed(_ goal: StewardGoal, binding: String, now: Date) throws {
        guard let notice = ResearchNotice.from(goal), notice.matches(goal) else { return }
        _ = try claimReminder(notice.receipt(in: binding), since: .distantPast, now: now)
    }
}
