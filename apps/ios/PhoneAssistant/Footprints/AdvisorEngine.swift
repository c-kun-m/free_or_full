import Foundation

enum Advice: Equatable, Sendable {
    case place(NearbyIdea)
    case city(ArrivalEvidence)
    case research(ResearchNotice, String)

    struct Message: Equatable, Sendable {
        var title: String
        var symbol: String
        var details: String
        var action: String
        var destination: FootprintRequest?
    }

    var message: Message {
        switch self {
        case .place(let idea):
            return Message(title: "附近有你想去的「\(idea.place.name)」", symbol: idea.place.kind.icon,
                           details: "\(idea.place.savedAt.travelDate()) 收藏 · \(trailDistance(idea.meters))",
                           action: "地图上看看", destination: .spot(idea.place.id))
        case .city(let event):
            return Message(title: "第一次来\(event.city?.title ?? "这里")？", symbol: "flag.circle.fill",
                           details: event.explanation, action: "核对城市", destination: .arrival(event.id))
        case .research(let result, _):
            return Message(title: "研究有了新结果", symbol: "book.closed.fill",
                           details: "\(result.title) · 已完成 \(result.step) 步", action: "查看成果")
        }
    }
}

struct AdviceEvidence: Sendable {
    var settings: FootprintPreferences
    var entries: [AgendaItem]?
    var binding: String?
    var notices = [ResearchNotice]()
    var authorized = false
    var location: LocationSample?
    var arrival: ArrivalEvidence?
    var spots = [SpotSummary]()
}

struct TimedAdvice: Equatable, Sendable {
    let card: Advice
    let expires: Date
}

extension FootprintStore {
    /// No network or model call in this decision. Perform potentially expensive
    /// distance calculations off the main actor and outside the write lock.
    /// Recheck records and claim exactly one receipt inside the same transaction.
    func takeAdvice(_ input: AdviceEvidence, now: Date = Date(),
                    calendar: Calendar = BookPeriod.calendar) throws -> TimedAdvice? {
        try Task.checkCancellation()
        let settings = input.settings
        guard let until = AdvisorPolicy.availableUntil(settings, now: now, entries: input.entries,
                                                        calendar: calendar) else { return nil }
        let results = AdvisorPolicy.research(input.notices, settings: settings, binding: input.binding,
                                             now: now, entries: input.entries, calendar: calendar)
        let ideas = AdvisorPolicy.nearby(settings: settings, now: now, approved: input.authorized,
                                        sample: input.location, entries: input.entries, spots: input.spots, calendar: calendar)
        let city = input.authorized && settings.mode != .manual ? input.arrival : nil
        guard !results.isEmpty || !ideas.isEmpty || city != nil else { return nil }
        return try transaction { conn in
            try Task.checkCancellation()
            let cap = min(until, now.addingTimeInterval(300))
            if let binding = input.binding, let notice = try nextResult(results, binding: binding) {
                let id = "offered-" + notice.receipt(in: binding)
                if try claimReminder(id, since: .distantPast, now: now, in: conn) {
                    return TimedAdvice(card: .research(notice, binding), expires: min(cap, notice.expiry))
                }
            }
            if let event = city, event.city != nil, event.valid, event.observed <= now,
               event.source == .foreground || settings.monitorVisits,
               now.timeIntervalSince(event.observed) < ArrivalPolicy.maximumAge,
               try previous(event.id, conn) == event,
               try claimReminder("city-" + event.id, since: .distantPast, now: now, in: conn) {
                return TimedAdvice(card: .city(event), expires: min(cap, event.observed.addingTimeInterval(ArrivalPolicy.maximumAge)))
            }
            if let idea = try nextNearby(ideas, now: now, calendar: calendar),
               idea.observedAt.addingTimeInterval(120) > now,
               try claimReminder(AdvisorPolicy.dailyKey, since: calendar.startOfDay(for: now), now: now, in: conn) {
                return TimedAdvice(card: .place(idea), expires: min(cap, idea.observedAt.addingTimeInterval(120)))
            }
            return nil
        }
    }
}
