import SwiftUI

private struct AdviceContext: Equatable {
    let active: Bool
    let preferences: FootprintPreferences
    let generation: Int
    let binding: String?
    let resultAvailable: Bool
    let researchRevision: UInt64
    let location: LocationSample?
    let arrival: ArrivalEvidence?
    let authorized: Bool
    let revision: UUID
}

struct AdvisorTrigger: View {
    @Environment(\.scenePhase) private var phase
    @EnvironmentObject private var hub: FootprintHub
    @EnvironmentObject private var model: AssistantModel
    @EnvironmentObject private var day: DayModel
    let foreground: Bool
    @Binding var card: Advice?
    @State private var reader = ResearchNoticeReader()
    @State private var presented: TimedAdvice?
    @State private var presentedFor: AdviceContext?

    private var context: AdviceContext {
        let p = hub.prefs
        let licensed = p.researchAdvice && model.isConnected && model.supportsResearchNotices &&
            model.bookBinding != nil && p.researchBinding == model.bookBinding
        return AdviceContext(active: foreground && phase == .active && hub.active && model.didRestore,
            preferences: p, generation: model.connectionGeneration, binding: model.bookBinding,
            resultAvailable: licensed, researchRevision: licensed ? model.researchRevision : 0,
            location: p.nearbyAdvice ? hub.fix : nil,
            arrival: p.mode == .manual ? nil : hub.snapshot.pending.first, authorized: hub.authorized && !hub.reduced,
            revision: day.changed)
    }

    var body: some View {
        Color.clear
            .task(id: context) {
                let key = context
                await evaluate(key)
                // One coalesced refresh after a live hint that arrived during
                // the minimum read interval, never an ongoing poll.
                guard current(key), key.resultAvailable, let binding = key.binding, let since = key.preferences.activeAt else { return }
                let session = ResearchNoticeReader.Session(binding: binding, generation: key.generation, enabledAt: since)
                guard let due = reader.deferredCheck(for: session, revision: key.researchRevision) else { return }
                do { try await Task.sleep(until: due, clock: .continuous) } catch { return }
                guard current(key) else { return }
                await evaluate(key)
            }
    }

    private func current(_ key: AdviceContext) -> Bool {
        !Task.isCancelled && key.active && context == key && hub.prefs.maySuggest(at: Date())
    }

    private func evaluate(_ key: AdviceContext) async {
        // A late location fix or a new pending city must not erase an
        // already-presented research result. Changes in consent, connection
        // or agenda always invalidate the old decision.
        if case .research = card, let previous = presented, card == previous.card,
           let old = presentedFor, current(key), key.resultAvailable,
           key.preferences == old.preferences, key.generation == old.generation,
           key.binding == old.binding, key.revision == old.revision, previous.expires > Date() {
            await dismissOnExpiry(previous)
            return
        }
        card = nil
        presented = nil
        presentedFor = nil
        let prefs = key.preferences
        guard current(key), key.resultAvailable || key.arrival != nil || prefs.nearbyAdvice else { return }
        // At most one read of an existing, explicitly authorized result feed.
        // A connection change during this await invalidates the entire decision.
        do {
            let entries = try await day.book.list(AgendaItem.self, limit: 1000)
            guard current(key), AdvisorPolicy.canAsk(prefs, now: Date(), entries: entries) else { return }
            var input = AdviceEvidence(settings: prefs, entries: entries, authorized: key.authorized,
                                       location: key.location, arrival: key.arrival, spots: hub.snapshot.spots)
            if key.resultAvailable, let api = model.api, let binding = key.binding, let enabled = prefs.activeAt {
                try await Task.sleep(for: .milliseconds(180))
                guard current(key) else { return }
                input.binding = binding
                let identity = ResearchNoticeReader.Session(binding: binding, generation: key.generation, enabledAt: enabled)
                input.notices = await reader.read(session: identity, revision: key.researchRevision) {
                    try await GoalService(api: api).notices()
                }
            }
            guard current(key), let delivery = try await hub.store.takeAdvice(input),
                  current(key), delivery.expires > Date() else { return }
            card = delivery.card
            presented = delivery
            presentedFor = key
            await dismissOnExpiry(delivery)
        } catch {
            if current(key) { card = nil }
        }
    }

    private func dismissOnExpiry(_ delivery: TimedAdvice) async {
        try? await Task.sleep(for: .seconds(max(0, delivery.expires.timeIntervalSinceNow)))
        if !Task.isCancelled && card == delivery.card { card = nil }
        if !Task.isCancelled { presented = nil; presentedFor = nil }
    }
}

struct AdviceCard: View {
    @EnvironmentObject private var model: AssistantModel
    @EnvironmentObject private var hub: FootprintHub
    @Binding var card: Advice?
    @Binding var reading: StewardGoal?
    let open: (FootprintRequest) -> Void
    @State private var loading = false

    @ViewBuilder var body: some View {
        if let card {
            let message = card.message
            VStack(alignment: .leading, spacing: 3) {
                switch card {
                case .city(let event):
                    if hub.authorized, !hub.reduced, hub.prefs.mode != .manual, hub.snapshot.pending.contains(event),
                       let destination = message.destination {
                        box(message) {
                            open(destination)
                        } ignore: {
                            Task {
                                do { try await hub.store.dismiss(event); await hub.reload() }
                                catch { model.error = error.localizedDescription }
                            }
                        }
                    }
                case .place(let idea):
                    if hub.authorized && !hub.reduced && hub.prefs.nearbyAdvice && hub.snapshot.saved(idea.place.id)?.spot == idea.place,
                       hub.snapshot.saved(idea.place.id)?.visited == false, let destination = message.destination {
                        box(message) {
                            open(destination)
                        } ignore: {
                            Task { _ = try? await hub.store.claimReminder(idea.id, since: Date(), now: Date()) }
                        }
                        Button("不再推荐这家店") {
                            self.card = nil
                            var spot = idea.place
                            spot.muted = true
                            Task {
                                do { try await hub.store.saveSpot(spot); await hub.reload() }
                                catch { model.error = error.localizedDescription }
                            }
                        }.font(.caption).foregroundStyle(.secondary).buttonStyle(.borderless)
                    }
                case .research(let result, let binding):
                    if model.isConnected, hub.prefs.researchAdvice, model.bookBinding == binding, hub.prefs.researchBinding == binding {
                        box(message) {
                            openResult(result, binding: binding)
                        } ignore: {
                            Task { _ = try? await hub.store.claimReminder(result.receipt(in: binding), since: .distantPast, now: Date()) }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal, 16).padding(.vertical, 6)
            .background(.regularMaterial)
        }
    }

    private func box(_ message: Advice.Message,
                     doAction: @escaping () -> Void, ignore: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(message.title, systemImage: message.symbol).font(.headline).foregroundStyle(Color.trailAction)
                .lineLimit(2)
                .accessibilityIdentifier("adviceTitle")
            Text(message.details).font(.subheadline).foregroundStyle(.secondary).lineLimit(4)
            HStack {
                Button(message.action, action: doAction).accessibilityIdentifier("openAdvice")
                if loading { ProgressView().controlSize(.small) }
                Spacer()
                Button("忽略") { card = nil; ignore() }
                    .foregroundStyle(.secondary).accessibilityIdentifier("skipAdvice")
            }.buttonStyle(.borderless).disabled(loading)
        }.padding(.vertical, 5)
    }

    private func openResult(_ notice: ResearchNotice, binding: String) {
        guard !loading, let api = model.api else { return }
        let epoch = model.connectionGeneration
        loading = true
        Task {
            defer { loading = false }
            do {
                let fresh = try await GoalService(api: api).detail(notice.id)
                guard epoch == model.connectionGeneration, model.isConnected, hub.active,
                      model.bookBinding == binding, hub.prefs.researchBinding == binding,
                      hub.prefs.researchAdvice, card == .research(notice,binding) else { return }
                card = nil
                guard notice.matches(fresh), notice.expiry > Date() else {
                    model.error = "研究目标已经变更，请从「管家」查看最新结果。"
                    return
                }
                reading = fresh
            } catch {
                if model.connectionGeneration == epoch, card == .research(notice,binding) {
                    card = nil
                    model.error = "暂时无法读取这份结果，请在「管家」里核对。没有重新执行任务。"
                }
            }
        }
    }
}
