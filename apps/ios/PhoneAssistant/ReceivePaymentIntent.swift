import AppIntents
import Foundation
import UIKit

extension PaymentSource: AppEnum {
    static var typeDisplayRepresentation: TypeDisplayRepresentation { "线索来源" }
    static var caseDisplayRepresentations: [Self: DisplayRepresentation] {
        [.wechat: "微信", .bank: "银行 App"]
    }
}

extension Notification.Name {
    static let paymentInboxChanged = Notification.Name("PaymentInboxChanged")
}

// An action in the main app target. The system automation supplies its
// parameters. The app has no access to other apps' notification history.
struct ReceivePaymentIntent: AppIntent {
    static var title: LocalizedStringResource { "接收交易线索" }
    static var description: IntentDescription {
        IntentDescription("从你指定的通知中筛选扣款和退款，仅在本机生成待核对线索。请先在「今日」开启对应来源。")
    }
    static var openAppWhenRun: Bool { false }
    @available(iOS 26, *)
    static var supportedModes: IntentModes { .background }

    @Parameter(title: "来源") var source: PaymentSource
    @Parameter(title: "通知标题") var notificationTitle: String?
    @Parameter(title: "通知副标题") var subtitle: String?
    @Parameter(title: "通知正文") var body: String?
    @Parameter(title: "通知时间") var notificationDate: Date?
    @Parameter(title: "投递编号（有稳定 UUID 时才填）") var deliveryID: String?
    @Parameter(title: "仅检查，不保存", default: false) var checkOnly: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("从\(\.$source)接收交易线索 \(\.$body)") {
            \.$notificationTitle
            \.$subtitle
            \.$notificationDate
            \.$deliveryID
            \.$checkOnly
        }
    }

    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let available = await MainActor.run { UIApplication.shared.isProtectedDataAvailable }
        let result = await receive(book: .shared, available: available)
        return .result(value: result.rawValue)
    }

    func receive(book: DayBook, available: Bool) async -> PaymentReceipt {
        guard available else { return .unavailable }
        let signal = PaymentSignal(source: source, title: notificationTitle ?? "",
                                   subtitle: subtitle ?? "", body: body ?? "",
                                   notifiedAt: notificationDate, deliveryID: deliveryID)
        do {
            let checking = checkOnly
            let result = try await book.receivePayment(signal, checkOnly: checking)
            if checking { return result }
            await MainActor.run {
                NotificationCenter.default.post(name: .paymentInboxChanged, object: nil)
            }
            return result
        } catch {
            // Never include transaction text or a database path in Shortcut output.
            return .unavailable
        }
    }
}
