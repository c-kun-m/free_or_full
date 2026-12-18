import Foundation
import Combine

struct AgendaDraft: Identifiable {
    let id = UUID()
    let item: AgendaItem
    var original: String?
}

struct AlertSnapshot: Sendable {
    var notices = Set<String>()
    var alarms: Set<UUID>? = []
    var canNotify = false
    var audible = false

    func delivery(for item: AgendaItem, now: Date) -> Delivery {
        if item.finished { return .completed }
        if item.paused { return .paused }
        if item.next(after: now) == nil { return .passed }
        switch item.channel {
        case .list: return .recorded
        case .notification:
            if !canNotify || !Set(item.notificationIDs).isSubset(of: notices) { return .needsSetup }
            return audible ? .ready : .quiet
        case .alarm:
            guard let alarms else { return .unavailable }
            return alarms.contains(item.ticket) ? .ready : .needsSetup
        }
    }
}

@MainActor
protocol AlertScheduling: AnyObject {
    func snapshot() async -> AlertSnapshot
    func install(_ item: AgendaItem) async throws
    func cancel(_ item: AgendaItem) async throws
    func discardOldAudio(keeping tickets: Set<UUID>)
}

@MainActor
final class AgendaModel: ObservableObject {
    @Published private(set) var entries: [AgendaItem] = []
    @Published private(set) var statuses: [UUID: Delivery] = [:]
    @Published private(set) var busy = false
    @Published var issue: String?
    private let book: DayBook
    private let scheduler: any AlertScheduling
    private var refreshID = UUID()
    private var failures: [UUID: String] = [:]

    init(book: DayBook = .shared, scheduler: any AlertScheduling = SystemAlerts()) {
        self.book = book
        self.scheduler = scheduler
    }

    private func capture(at now: Date) async throws {
        let marker = UUID()
        refreshID = marker
        let stored = try await book.list(AgendaItem.self, limit: 1000)
        let snapshot = await scheduler.snapshot()
        guard refreshID == marker else { return }
        var states = [UUID: Delivery]()
        var keep = Set<UUID>()
        var dated: [(AgendaItem, Date)] = []
        for record in stored {
            let next = record.next(after: now)
            var state = snapshot.delivery(for: record, now: now)
            if let failure = failures[record.id], state == .needsSetup || state == .unavailable { state = .failed(failure) }
            if record.spoken && record.active && (next != nil || now.timeIntervalSince(record.date) < 90) {
                keep.insert(record.ticket)
            }
            states[record.id] = state
            dated.append((record, next ?? Date.distantFuture))
        }
        entries = dated.sorted { a,b in
            if a.1 == b.1 { return a.0.date > b.0.date }
            return a.1 < b.1
        }.map(\.0)
        statuses = states
        scheduler.discardOldAudio(keeping: keep)
    }

    func refresh(at now: Date = Date()) async {
        guard !busy else { return }
        do { try await capture(at: now); issue = nil }
        catch { issue = error.localizedDescription }
    }

    // A saved intent and a confirmed system schedule are separate states.
    // Never advertise a successful alarm after denial, interruption or a
    // partial submission. Refresh only inspects, it never re-arms a user stop.
    @discardableResult func save(_ incoming: AgendaItem, at now: Date = Date()) async throws -> Delivery {
        guard !busy else { throw AlertIssue.conflict }
        busy = true
        refreshID = UUID()
        defer { busy = false }
        var item = incoming
        item.title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard item.valid else { throw AlertIssue.invalid }
        if item.active && item.channel != .list {
            guard AlertChannel.supported.contains(item.channel) else { throw AlertIssue.unsupported }
            guard item.next(after: now) != nil else { throw AlertIssue.stale }
        }
        let current = try await book.one(AgendaItem.self, id: item.id)
        if var existing = current {
            if item.revision < Int.max && item.revision + 1 == existing.revision {
                existing.revision = item.revision
                // Tickets are allocated locally when replacing the system
                // schedule and are not part of a user's retried edit.
                existing.ticket = item.ticket
                if existing == item {
                    try await capture(at: now)
                    return statuses[item.id] ?? .unavailable
                }
            }
            guard current?.revision == item.revision else { throw BookError.changed }
            // Cancel the old ticket before replacing or deleting its record.
            // If this fails the original item remains available to the user.
            try await scheduler.cancel(existing)
            item.ticket = UUID()
        } else {
            guard item.revision == 0 else { throw BookError.changed }
            if try await book.list(AgendaItem.self, limit: 1, offset: 999).isEmpty == false { throw AlertIssue.tooMany }
        }
        do {
            try await book.save([item])
        } catch {
            try? await capture(at: now)
            throw error
        }
        failures[item.id] = nil
        if item.active && item.channel != .list {
            do {
                try await scheduler.install(item)
            } catch {
                // Installation may have partially succeeded for a workweek.
                try? await scheduler.cancel(item)
                failures[item.id] = (error as? AlertIssue ?? .unavailable).localizedDescription
            }
        }
        try await capture(at: now)
        let result = statuses[item.id] ?? .unavailable
        issue = result.warning ? "行程已保留。\(result.text)" : nil
        return result
    }

    func change(_ item: AgendaItem) async {
        do { try await save(item) }
        catch { issue = error.localizedDescription }
    }

    func remove(_ item: AgendaItem) async {
        guard !busy else { return }
        busy = true
        refreshID = UUID()
        defer { busy = false }
        do {
            guard let stored = try await book.one(AgendaItem.self, id: item.id),
                  stored.revision == item.revision else { throw BookError.changed }
            try await scheduler.cancel(stored)
            try await book.remove(stored)
            failures[stored.id] = nil
            try await capture(at: Date())
            issue = nil
        } catch {
            try? await capture(at: Date())
            issue = error.localizedDescription
        }
    }
}
