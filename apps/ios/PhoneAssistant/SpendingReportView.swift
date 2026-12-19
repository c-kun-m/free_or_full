import SwiftUI

struct SpendingReportView: View {
    @Environment(\.dismiss) private var dismiss
    let report: SpendingReport

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("本机账本", systemImage: "book.closed.fill")
                            .font(.subheadline.weight(.medium)).foregroundStyle(.tint)
                        Text(report.text).font(.body).lineSpacing(5)
                            .textSelection(.enabled).accessibilityIdentifier("spendingNarrative")
                    }.padding(.horizontal, 4)
                    ForEach(report.rows) { row in
                        breakdown(row)
                    }
                    Text("按 \(timestamp) 的账本生成。仅统计已保存支出，不含待核对的线索。暂无记录不代表没有消费。")
                        .font(.footnote).foregroundStyle(.secondary).padding(.horizontal, 4)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("支出简报")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }.accessibilityIdentifier("closeSpendingReport")
                }
            }
        }
    }

    private var dateStyle: Date.FormatStyle {
        var style = Date.FormatStyle().year().month().day().locale(Locale(identifier: "zh_CN"))
        style.timeZone = report.timeZone
        return style
    }

    private var timestamp: String {
        report.created.formatted(dateStyle.hour().minute()) + "（\(report.timeZone.identifier)）"
    }

    private func period(_ interval: DateInterval) -> String {
        let first = interval.start.formatted(dateStyle)
        let end = min(report.created, interval.end.addingTimeInterval(-1))
        let last = end.formatted(dateStyle)
        let range = first == last ? first : first + " 至 " + last
        return range + (report.created < interval.end ? " · 截至提问时" : "")
    }

    private func breakdown(_ row: SpendingReport.Row) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(row.label).font(.headline)
                Text(period(row.interval)).font(.caption).foregroundStyle(.secondary)
            }
            if row.totals.count > 0 {
                Text("¥" + Yuan.text(row.totals.fen))
                    .font(.system(.title, design: .rounded).weight(.semibold))
                    .monospacedDigit().accessibilityLabel("合计 " + Yuan.display(row.totals.fen))
                    .accessibilityIdentifier("reportAmount")
                Divider()
                ForEach(row.totals.groups) { group in
                    VStack(alignment: .leading, spacing: 7) {
                        ViewThatFits(in: .horizontal) {
                            HStack {
                                Label(group.kind.rawValue, systemImage: group.kind.icon)
                                Spacer(minLength: 8)
                                Text("\(group.count) 笔").foregroundStyle(.secondary)
                                Text(Yuan.display(group.fen)).monospacedDigit()
                            }.fixedSize(horizontal: false, vertical: true)
                            VStack(alignment: .leading, spacing: 4) {
                                Label(group.kind.rawValue, systemImage: group.kind.icon)
                                Text("\(group.count) 笔 · \(Yuan.display(group.fen))")
                            }
                        }.font(.subheadline)
                        ProgressView(value: Double(group.fen), total: Double(row.totals.fen))
                            .tint(group.kind.tint).accessibilityHidden(true)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(group.kind.rawValue)，\(group.count) 笔，\(Yuan.display(group.fen))")
                }
            } else {
                Label("暂无记录", systemImage: "tray")
                    .foregroundStyle(.secondary).accessibilityIdentifier("reportNoRecords")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
    }
}
