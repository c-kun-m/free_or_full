import Foundation

extension AdvisorPolicy {
    /// Look for one opening today or tomorrow. A suspended chat has no timer.
    /// Check the agenda again on wake, including the dates on either side of
    /// midnight. Overlapping quiet intervals are merged in one sorted pass.
    static func nextOpening(_ settings: FootprintPreferences, now: Date, entries: [AgendaItem]?,
                            calendar: Calendar = BookPeriod.calendar) -> Date? {
        guard settings.validLimits, let entries, entries.count < 1_000,
              let today = calendar.dateInterval(of: .day, for: now) else { return nil }
        let active = entries.filter(\.active)
        guard active.allSatisfy(\.valid) else { return nil }
        let lead = TimeInterval(settings.freeMinutes * 60)
        for day in [today.start, today.end] {
            guard let span = calendar.dateInterval(of: .day, for: day),
                  let start = calendar.date(bySettingHour: settings.startHour, minute: 0, second: 0, of: day),
                  let end = settings.endHour == 24 ? span.end :
                    calendar.date(bySettingHour: settings.endHour, minute: 0, second: 0, of: day) else { return nil }
            var candidate = max(now, start)
            guard candidate < end else { continue }
            var blocks = [Date]()
            for item in active {
                if Task.isCancelled { return nil }
                var cursor = candidate.addingTimeInterval(-afterStart)
                while let next = item.next(after: cursor, calendar: calendar), next.timeIntervalSince(end) < lead {
                    guard next > cursor else { return nil }
                    blocks.append(next)
                    cursor = next
                }
            }
            for event in blocks.sorted() {
                if event.timeIntervalSince(candidate) > lead { break }
                candidate = max(candidate, event.addingTimeInterval(afterStart))
                if candidate >= end { break }
            }
            if candidate < end, canAsk(settings, now: candidate, entries: entries, calendar: calendar) {
                return candidate
            }
        }
        return nil
    }
}

extension FootprintStore {
    // Keep recurrence calculations off the UI actor. A date is only a
    // scheduling hint, never permission to read or show a result.
    func nextAdviceOpening(_ settings: FootprintPreferences, entries: [AgendaItem], now: Date) -> Date? {
        if AdvisorPolicy.canAsk(settings, now: now, entries: entries) { return now }
        return AdvisorPolicy.nextOpening(settings, now: now, entries: entries)
    }
}
