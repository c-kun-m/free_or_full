import SwiftUI

// Only replaces the entry point of an isolated --channel-flow simulator build.
@main
struct ChannelProbeApp: App {
    @StateObject private var model = AssistantModel()
    @State private var ready = false
    @State private var failed = false

    var body: some Scene {
        WindowGroup {
            if ready {
                ContentView().environmentObject(model).environmentObject(FootprintHub.shared)
            } else if failed {
                Text("Channel fixture failed")
            } else {
                ProgressView().task { await seed() }
            }
        }
    }

    private func seed() async {
        do {
            guard Bundle.main.bundleIdentifier?.hasPrefix("com.phoneassistant.channelprobe.") == true
            else { throw BookError.invalid }
            let db = DayBook.shared
            let before = try await db.paymentInbox()
            guard before.items.isEmpty, before.stats.isEmpty, try await db.list(Expense.self).isEmpty else {
                throw BookError.changed
            }
            let now = Date()
            let yesterday = BookPeriod.day.interval(at: now, offset: -1).start.addingTimeInterval(3600)
            try await db.save([
                Expense(date: now, title: "午饭", fen: 2500, kind: .food, channel: .wechat),
                Expense(date: now, title: "地铁", fen: 300, kind: .transport, channel: .wechat),
                Expense(date: now, title: "微信消费", fen: 4000, kind: .daily, source: "import")
            ])
            for source in PaymentSource.allCases { try await db.setPaymentSource(source, enabled: true) }
            for (source, body, date) in [(PaymentSource.wechat, "已扣款 12 元", now),
                                         (.wechat, "已扣款 9 元", yesterday), (.bank, "扣款 7 元", yesterday),
                                         (.wechat, "退款成功 20 元", yesterday)] {
                let action = ReceivePaymentIntent()
                action.source = source
                action.notificationTitle = source == .wechat ? "微信支付" : "动账通知"
                action.body = body
                action.notificationDate = date
                action.deliveryID = UUID().uuidString
                _ = try await action.perform()
            }
            let inbox = try await db.paymentInbox()
            guard inbox.items.count == 4, inbox.batchDraft?.entries.count == 3 else { throw BookError.invalid }
            ready = true
        } catch { failed = true }
    }
}
