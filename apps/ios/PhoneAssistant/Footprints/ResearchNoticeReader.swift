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
        let retryAfter: ContinuousClock.Instant
    }
    private var last: Attempt?

    /// Coalesce rapid UI changes within the same connection. A slow or
    /// disconnected computer should not hold up on-phone suggestions.
    func read(session: Session, now: ContinuousClock.Instant = .now,
              timeout: Duration = .milliseconds(1_200),
              fetch: @escaping @Sendable () async throws -> [ResearchNotice]) async -> [ResearchNotice] {
        guard !Task.isCancelled, !session.binding.isEmpty else { return [] }
        if let last, session == last.session, now < last.retryAfter { return [] }
        let attempt = Attempt(session: session, retryAfter: now.advanced(by: .seconds(30)))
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
        guard last?.id == attempt.id, !Task.isCancelled else { return [] }
        return selected
    }
}
