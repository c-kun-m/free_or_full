import Foundation
import Combine

struct ExpenseDraft: Identifiable {
    let id = UUID()
    let entries: [Expense]
    var original: String?
    var receiptNotice: String?
    var prior: Expense?
    var paymentReview: PaymentReview?
    var editing: Bool { entries.first?.revision != 0 }
}

struct DayReply: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let period: BookPeriod?
    let offset: Int
    let allowAutomaticRead: Bool
    let report: SpendingReport?
    let trail: FootprintRequest?

    init(_ text: String, period: BookPeriod? = nil, offset: Int = 0, allowAutomaticRead: Bool = true,
         report: SpendingReport? = nil, trail: FootprintRequest? = nil) {
        self.allowAutomaticRead = allowAutomaticRead
        self.report = report
        self.trail = trail
        self.text = text
        self.period = period
        self.offset = offset
    }
}

@MainActor
final class DayModel: ObservableObject {
    struct LedgerSelection: Equatable {
        var period = BookPeriod.day
        var offset = 0
        var filter = SpendingFilter()
        var start = 0
        var limit = 50
    }
    static let pageSize = 200
    let book: DayBook
    @Published private(set) var selection = LedgerSelection()
    var period: BookPeriod { selection.period }
    var offset: Int { selection.offset }
    var filter: SpendingFilter { selection.filter }
    @Published var sticker: StickerPrompt?
    @Published var activityDraft: ActivityDraft?
    @Published var activityRevision = UUID()
    @Published var alternatives: ExpenseAlternatives?
    @Published var sheet: ExpenseDraft?
    @Published var agendaDraft: AgendaDraft?
    @Published var agendaReview: AgendaReview?
    @Published var reply: DayReply?
    @Published var issue: String?
    @Published private(set) var saving = false
    @Published private(set) var spending = Spending(groups: [])
    @Published private(set) var coverage = SpendingCoverage()
    @Published private(set) var expenses: [Expense] = []
    @Published private(set) var changed = UUID()
    @Published private(set) var lastRefresh = Date()
    private var generation = UUID()
    private var loadedInterval: DateInterval?
    private var latestCommand = UUID()
    private var reportRefresh = UUID()
    var interval: DateInterval { period.interval(at: lastRefresh, offset: offset) }

    init(book: DayBook = .shared) { self.book = book }

    func changedAfterRestore() {
        changed = UUID()
        activityRevision = UUID()
        choose(.day, filter: SpendingFilter())
        show(nil)
    }

    func choose(_ period: BookPeriod, offset: Int = 0, filter: SpendingFilter? = nil) {
        let next = LedgerSelection(period: period, offset: offset, filter: filter ?? self.filter)
        guard next != selection else { return }
        selection = next
        clearLedger()
    }

    func apply(_ filter: SpendingFilter) {
        choose(period, offset: offset, filter: filter)
    }

    func moreEntries() {
        guard selection.start + selection.limit < spending.count else { return }
        if selection.limit < Self.pageSize {
            selection.limit += 50
        } else {
            selection.start += Self.pageSize
            expenses = []
        }
    }

    func previousEntries() {
        guard selection.start > 0 else { return }
        selection.start = max(0, selection.start - Self.pageSize)
        expenses = []
    }

    private func clearLedger() {
        generation = UUID()
        spending = Spending(groups: [])
        expenses = []
        coverage = SpendingCoverage()
        loadedInterval = nil
    }

    func refresh(at date: Date = Date()) async {
        let selected = period.interval(at: date, offset: offset)
        if let loadedInterval, selected != loadedInterval {
            selection.start = 0
            clearLedger()
        }
        let current = UUID()
        generation = current
        let request = selection
        lastRefresh = date
        do {
            let (summary, items, coverage) = try await book.ledger(selected, filter: request.filter, through: date,
                                                                   limit: request.limit, offset: request.start)
            guard !Task.isCancelled, current == generation, selected == interval, selection == request else { return }
            if items.isEmpty, request.start > 0 {
                selection.start = (max(summary.count - 1, 0) / Self.pageSize) * Self.pageSize
                await refresh(at: date)
                return
            }
            loadedInterval = selected
            spending = summary
            expenses = items
            self.coverage = coverage
            issue = nil
        } catch {
            guard !Task.isCancelled, current == generation, request == selection else { return }
            clearLedger()
            issue = error.localizedDescription
        }
        await refreshReport(at: date)
    }

    // Recompute the last answer in place after a review, edit, deletion,
    // background delivery or sync. Never speak an unsolicited correction or
    // overwrite a newer command, even if the user has already left the sheet.
    func refreshReport(at date: Date = Date()) async {
        guard let old = reply?.report else { return }
        let current = UUID()
        reportRefresh = current
        let command = latestCommand
        let query = old.question
        guard query.intervals(at: date) == old.rows.map(\.interval) else {
            show(DayReply("日期范围已改变，请重新查账。", allowAutomaticRead: false))
            return
        }
        do {
            let report = try await book.spendingReport(query, at: date)
            guard !Task.isCancelled, command == latestCommand, current == reportRefresh,
                  reply?.report?.id == old.id, report.rows != old.rows || report.text != old.text else { return }
            reply = DayReply(report.text, period: query.period, offset: query.offset,
                             allowAutomaticRead: false, report: report)
        } catch {
            guard !Task.isCancelled, command == latestCommand, current == reportRefresh,
                  reply?.report?.id == old.id else { return }
            reply = DayReply(error.localizedDescription, allowAutomaticRead: false)
        }
    }

    func show(_ reply: DayReply?) {
        latestCommand = UUID()
        self.reply = reply
    }

    func lookupTrail(_ query: SavedTrailQuery, store: FootprintStore = .shared,
                     stillAllowed: () -> Bool) async {
        let ticket = UUID()
        latestCommand = ticket
        reply = nil
        let answer: DayReply
        do { answer = try await store.answer(query) }
        catch { answer = DayReply("没能读取足迹，请解锁手机后重试。", allowAutomaticRead: false) }
        if ticket == latestCommand && !Task.isCancelled && stillAllowed() { reply = answer }
    }

    func lookup(_ key: OfflineLookup, entries: [MemoryEntry]?, chats: [ChatTurnRecord]) async {
        let token = UUID()
        latestCommand = token
        reply = nil
        let result = await key.search(entries: entries, chats: chats)
        if !Task.isCancelled && token == latestCommand { reply = result }
    }

    func command(_ intent: LocalCommand, original: String, at date: Date = Date()) async {
        let id = UUID()
        latestCommand = id
        switch intent {
        case .activity(let item):
            activityDraft = ActivityDraft(item: item, original: original)
        case .activityReport(let query):
            do {
                let interval = query.period.interval(at: date, offset: query.offset)
                let groups = try await book.activities(interval, title: query.title, unit: query.unit)
                if id == latestCommand && !Task.isCancelled { reply = DayReply(query.answer(groups)) }
            } catch { if id == latestCommand { reply = DayReply(error.localizedDescription) } }
        case .changeAgenda(let change):
            do {
                let rows = try await book.list(AgendaItem.self, limit: 1000)
                guard !Task.isCancelled && id == latestCommand else { return }
                let options = change.candidates(rows, now: date)
                if options.isEmpty {
                    reply = DayReply("没有找到可这样修改的提醒。请核对时间和关键词，或在「今日」手动编辑。当前行程未改变。")
                } else { agendaReview = AgendaReview(change: change, options: options, original: original) }
            } catch { if id == latestCommand { reply = DayReply(error.localizedDescription) } }
        case .agenda(let event):
            agendaDraft = AgendaDraft(item: event, original: original)
        case .upcoming(let days):
            let range = BookPeriod.day.interval(at: date, offset: days)
            let label = ["今天", "明天", "后天"][min(2, max(days, 0))]
            do {
                let records = try await book.list(AgendaItem.self, limit: 1000)
                let events: [(Date, String)] = records.compactMap { event in
                    guard let when = event.occurrence(in: range), when > date else { return nil }
                    return (when, event.displayTitle)
                }.sorted { $0.0 < $1.0 }
                let top = events.prefix(5).map { "\($0.0.formatted(date: .omitted, time: .shortened)) \($0.1)" }
                if id == latestCommand && !Task.isCancelled {
                    reply = DayReply(events.isEmpty ? "\(label)没有待办行程。" :
                        "\(label)有 \(events.count) 项待办行程。\(top.joined(separator: "，"))。")
                }
            } catch { if id == latestCommand { reply = DayReply(error.localizedDescription) } }
        case .correct(let correction):
            do {
                let matches = try await book.candidates(correction, at: date)
                guard latestCommand == id && !Task.isCancelled else { return }
                guard let first = matches.first else {
                    reply = DayReply("\(BookPeriod.day.label(correction.offset))没找到匹配的支出，账本没有变动。")
                    return
                }
                let choice = ExpenseAlternatives(matches: matches, amount: correction.fen, original: original)
                if matches.count == 1 { sheet = choice.edit(first) }
                else { alternatives = choice }
            } catch { if latestCommand == id { reply = DayReply(error.localizedDescription) } }
        case .clarify(let text):
            reply = DayReply(text)
        case .expenses(let drafts):
            sheet = ExpenseDraft(entries: drafts, original: original)
        case .spendingReport(let query):
            do {
                let report = try await book.spendingReport(query, at: date)
                guard latestCommand == id && !Task.isCancelled else { return }
                reply = DayReply(report.text, period: query.period, offset: query.offset, report: report)
            } catch {
                if latestCommand == id { reply = DayReply(error.localizedDescription) }
            }
        case .spending(let range, let back):
            do {
                let summary = try await book.spending(range.interval(at: date, offset: back), through: date)
                guard latestCommand == id && !Task.isCancelled else { return }
                reply = DayReply(summary.summary(range.label(back)), period: range, offset: back)
            } catch {
                if latestCommand == id { reply = DayReply(error.localizedDescription) }
            }
        }
    }

    func save(_ entries: [Expense], from draft: ExpenseDraft) async throws {
        guard !saving, !entries.isEmpty else { throw BookError.invalid }
        saving = true
        defer { saving = false }
        let normalized = entries.map { row in
            var item = row
            if item.source == nil {
                item.source = draft.receiptNotice != nil ? "screenshot" : (draft.original != nil && !draft.editing ? "command" : "manual")
            }
            if item.offsetMinutes == nil || draft.entries.first(where: { $0.id == row.id })?.date != row.date {
                item.offsetMinutes = TimeZone.current.secondsFromGMT(for: row.date) / 60
            }
            return item
        }
        let result = try await book.save(normalized, accepting: draft.paymentReview)
        latestCommand = UUID()
        if draft.original != nil {
            let total = result.reduce(Int64(0)) { $0 + $1.fen }
            let today = result.allSatisfy { BookPeriod.calendar.isDateInToday($0.date) }
            let text = draft.editing ? "这笔支出已更正为 \(Yuan.display(total))。" :
                "已在手机记录 \(result.count) 笔支出，合计 \(Yuan.display(total))。"
            reply = DayReply(text, period: today ? .day : nil)
        } else if reply?.report == nil {
            reply = nil
        }
        changed = UUID()
        await refresh()
    }

    func remove(_ entry: Expense) async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            try await book.remove(entry)
            latestCommand = UUID()
            changed = UUID()
            if reply?.report == nil { reply = nil }
            await refresh()
        } catch { issue = error.localizedDescription }
    }
}
