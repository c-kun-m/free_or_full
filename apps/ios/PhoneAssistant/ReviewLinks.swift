import SwiftUI

/// The report and the day view share exactly the same inbox boundaries.
/// Use individual buttons so a list row cannot activate two destinations.
struct ReviewLinks: View {
    let openReview: (PaymentWindow) -> Void
    let coverage: SpendingCoverage
    let filter: SpendingFilter
    let interval: DateInterval
    let through: Date
    let showUnmarked: () -> Void

    private func open(_ channel: ChannelSelection) {
        openReview(PaymentWindow(interval: interval, channel: channel, through: through))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            if coverage.review.count > 0 {
                Button {
                    open(filter.channel)
                } label: {
                    Label("核对 \(coverage.review.count) 条\(filter.channel.spoken)交易线索", systemImage: "tray.full")
                        .fontWeight(.medium)
                }
                .accessibilityIdentifier("openScopedReview")
                if filter.category != nil {
                    Text("这些线索还没有分类，需核对后再归类。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if coverage.review.duplicates > 0 {
                    Label("其中 \(coverage.review.duplicates) 条扣款疑似重复", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange).font(.footnote)
                        .accessibilityIdentifier("reviewDuplicates")
                }
                if coverage.review.refunds > 0 {
                    let count = coverage.review.refunds
                    let refund = Yuan.display(coverage.review.refundFen)
                    Text("\(count) 条退款线索共 \(refund)，未抵扣\(count > 1 ? "，可能重复" : "")。")
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("reviewRefunds")
                }
            }
            if coverage.unmarkedReview.count > 0 {
                Button("核对 \(coverage.unmarkedReview.count) 条渠道不明的线索", systemImage: "questionmark.circle") {
                    open(.unmarked)
                }
                .accessibilityIdentifier("openUnmarkedReview")
            }
            if coverage.unmarked > 0 {
                Button("补充 \(coverage.unmarked) 笔\(filter.category?.rawValue ?? "")支出的渠道", systemImage: "pencil.line") {
                    showUnmarked()
                }
                .accessibilityIdentifier("openUnmarkedExpenses")
            }
        }
        .font(.subheadline)
        .buttonStyle(.borderless)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}
