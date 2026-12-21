import SwiftUI

struct VisitWindowRequest: Equatable, Sendable {
    let window: VisitWindow
    let snapshot: UUID

    struct Response: Sendable {
        let request: VisitWindowRequest
        let data: TrailSnapshot?
    }
}

struct VisitWindowMenu: View {
    let selection: VisitWindow?
    let choose: (VisitWindow) -> Void
    var body: some View {
        Menu {
            ForEach(VisitWindow.choices, id: \.name) { item in
                Button(item.name) {
                    if let window = VisitWindow(item.unit, at: Date(), offset: item.offset) { choose(window) }
                }.accessibilityIdentifier("visitPeriod-" + item.name)
            }
        } label: {
            if let selection {
                HStack(spacing: 4) {
                    Text(selection.caption).font(.subheadline.bold()).lineLimit(2).minimumScaleFactor(0.85)
                    Image(systemName: "chevron.down").font(.caption2.bold())
                }.foregroundStyle(Color.trailAction)
                    .frame(minHeight: 30)
            } else {
                Label("回顾", systemImage: "calendar").font(.subheadline.weight(.medium))
                    .padding(.horizontal, 12).frame(minHeight: 34)
                    .foregroundStyle(Color.trailAction)
                    .background(Color.teal.opacity(0.12), in: Capsule())
            }
        }
        .accessibilityLabel(selection?.caption ?? "按日期回顾足迹")
        .accessibilityIdentifier("visitWindowMenu")
    }
}

struct VisitWindowBar: View {
    let window: VisitWindow
    let response: VisitWindowRequest.Response?
    let choose: (VisitWindow?) -> Void
    let retry: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            step(-1)
            VStack(spacing: 0) {
                VisitWindowMenu(selection: window) { choose($0) }
                if let response {
                    if let data = response.data {
                        Text(data.visitCount == 0 ? "这段时间没有到访记录" :
                            "\(data.cities.count) 座城市 · \(data.spots.count) 个地点 · \(data.visitCount) 条到访")
                            .font(.caption).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).accessibilityIdentifier("visitWindowSummary")
                    } else {
                        Button("暂时无法读取，点此重试", action: retry).font(.caption)
                    }
                } else {
                    ProgressView().controlSize(.mini).accessibilityLabel("正在读取到访记录")
                }
            }.frame(maxWidth: .infinity)
            step(1)
            Button { choose(nil) } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    .frame(width: 40, height: 44).contentShape(Rectangle())
            }.accessibilityLabel("退出回顾").accessibilityIdentifier("closeVisitWindow")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8).padding(.vertical, 6)
        .background(Color.teal.opacity(0.065))
    }

    private func step(_ amount: Int) -> some View {
        let target = window.shifted(by: amount)
        return Button {
            if let target { choose(target) }
        } label: {
            Image(systemName: amount > 0 ? "chevron.right" : "chevron.left")
                .font(.subheadline.bold()).frame(width: 40, height: 44).contentShape(Rectangle())
        }
        .disabled(target == nil)
        .accessibilityLabel((amount > 0 ? "下一" : "上一") + window.unit.rawValue)
        .accessibilityIdentifier(amount > 0 ? "nextVisitWindow" : "previousVisitWindow")
    }
}
