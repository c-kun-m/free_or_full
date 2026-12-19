import SwiftUI

// Copied over the entry point ONLY in check-ios-loopback.py's disposable
// simulator project. This file is never part of the distributed app.
@main
struct PaymentProbeApp: App {
    @StateObject private var model = AssistantModel()
    @State private var ready = false
    @State private var failed = false

    var body: some Scene {
        WindowGroup {
            if ready {
                ContentView().environmentObject(model)
            } else if failed {
                Text("Payment fixture failed")
            } else {
                ProgressView().task { await deliver() }
            }
        }
    }

    private func deliver() async {
        do {
            guard Bundle.main.bundleIdentifier?.hasPrefix("com.phoneassistant.paymentprobe.") == true
            else { throw BookError.invalid }
            let db = DayBook.shared
            let before = try await db.paymentInbox()
            guard before.items.isEmpty, before.stats.isEmpty else { throw BookError.changed }
            for source in PaymentSource.allCases { try await db.setPaymentSource(source, enabled: true) }
            let key = UUID().uuidString
            let samples: [(PaymentSource, String, String?)] = [
                (.wechat, "实付 25.00 元", key), (.wechat, "实付 25.00 元", key),
                (.bank, "消费人民币 12.50 元，交易渠道微信，余额 306.00 元", nil),
                (.bank, "扣款 6.00 元", nil), (.wechat, "支付成功 6.00 元", nil),
                (.wechat, "退款成功 5.00 元", nil), (.wechat, "待付款 33 元", nil),
                (.bank, "验证码用于支付，扣款 100 元", nil)
            ]
            for (source, text, id) in samples {
                let action = ReceivePaymentIntent()
                action.source = source
                action.notificationTitle = source == .wechat ? "微信支付" : "动账通知"
                action.body = text
                action.deliveryID = id
                _ = try await action.perform()
            }
            let after = try await db.paymentInbox()
            let rows = try await db.list(Expense.self)
            guard after.items.count == 5, after.stats[.wechat]?.replayed == 1,
                  after.batchDraft?.entries.count == 2, rows.isEmpty else { throw BookError.invalid }
            ready = true
        } catch { failed = true }
    }
}
