import Foundation

/// Only a read of the existing paired computer's completed-goal feed.
/// No titles, questions or results are cached across activations.
@MainActor
final class ResearchNoticeReader {
    struct Session: Equatable, Sendable {
        let binding: String
        let generation: Int
        let enabledAt: Date
    }
    private struct Attempt {
        let id = UUID()
        let session: Session
        let revision: UInt64
        var abandoned = false
        let retryAfter: ContinuousClock.Instant
    }
    private var last: Attempt?

    /// A completion or UI cancellation during the 30-second window merits
    /// one deferred check. No timer runs when the feed has not changed.
    func deferredCheck(for session: Session, revision: UInt64) -> ContinuousClock.Instant? {
        guard let last, session == last.session, last.abandoned || revision != last.revision else { return nil }
        return last.retryAfter
    }

    /// Coalesce rapid UI changes within the same connection. A slow or
    /// disconnected computer should not hold up on-phone suggestions.
    func read(session: Session, revision: UInt64 = 0, now: ContinuousClock.Instant = .now,
              timeout: Duration = .milliseconds(1_200),
              fetch: @escaping @Sendable () async throws -> [ResearchNotice]) async -> [ResearchNotice] {
        guard !Task.isCancelled, !session.binding.isEmpty else { return [] }
        if let last, session == last.session, now < last.retryAfter { return [] }
        let attempt = Attempt(session: session, revision: revision, retryAfter: now.advanced(by: .seconds(30)))
        last = attempt
        let selected = await withTaskGroup(of: [ResearchNotice].self) { group in
            group.addTask {
                do {
                    try Task.checkCancellation()
                    return Array(try await fetch().prefix(24))
                } catch { return [] }
            }
            group.addTask {
                try? await Task.sleep(for: timeout)
                return []
            }
            let first = await group.next() ?? []
            group.cancelAll()
            return first
        }
        guard last?.id == attempt.id else { return [] }
        if Task.isCancelled { last?.abandoned = true; return [] }
        return selected
    }
}

/// Socket-local permission. An old companion or a different pairing never
/// receives a control frame. No research metadata is in the wakeup itself.
struct ResearchSubscription: Sendable {
    var consent: String?
    private(set) var watching: String?
    mutating func disconnected() { watching = nil }
    mutating func update(binding: String?, supported: Bool) -> String? {
        guard supported else { disconnected(); return nil }
        let requested = binding == consent && consent?.isEmpty == false ? binding : nil
        guard requested != watching else { return nil }
        watching = requested
        return requested == nil ? "research off" : "research on"
    }
    func accepts(_ event: EventMessage, binding: String?) -> Bool {
        event.type == "research.refresh" && event.event_seq == 0 && event.payload.chat_id == nil &&
        event.payload.task_id == nil && event.payload.version == nil && watching != nil &&
        watching == binding && binding == consent
    }
}
