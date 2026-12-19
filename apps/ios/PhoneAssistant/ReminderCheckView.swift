import SwiftUI

enum ReminderSample: String, CaseIterable, Identifiable {
    case notice, alarm, voiceNotice, voiceAlarm, hidden
    var id: Self { self }
    var label: String {
        switch self {
        case .notice: "本地通知"
        case .alarm: "系统闹钟"
        case .voiceNotice: "通知朗读"
        case .voiceAlarm: "闹钟朗读"
        case .hidden: "隐藏通知详情"
        }
    }
    var phrase: String {
        switch self {
        case .notice: "蓝杯测试一"
        case .alarm: "蓝杯测试二"
        case .voiceNotice: "记得带蓝色水杯"
        case .voiceAlarm: "请收好绿色雨伞"
        case .hidden: "隐私测试五"
        }
    }
    var channel: AlertChannel { self == .alarm || self == .voiceAlarm ? .alarm : .notification }

    func draft(at now: Date) -> AgendaDraft {
        // Round up to the next whole minute, leaving at least two minutes to
        // approve the draft, grant any permission and lock the phone.
        let next = Date(timeIntervalSince1970: ceil(now.timeIntervalSince1970 / 60) * 60 + 120)
        var item = AgendaItem(title: phrase, date: next, channel: channel)
        item.spoken = self == .voiceNotice || self == .voiceAlarm
        item.hideDetail = self == .hidden
        return AgendaDraft(item: item)
    }
}

struct ReminderCheckView: View {
    @EnvironmentObject private var day: DayModel

    var body: some View {
        List {
            Section("准备") {
                Text("佩戴并解锁已配对的 Apple Watch，检查连接、通知镜像、声音和专注设置。先用普通通知，再单独测试闹钟。")
            }
            Section {
                ForEach(ReminderSample.allCases) { sample in
                    Button {
                        day.agendaDraft = sample.draft(at: Date())
                    } label: {
                        HStack {
                            Image(systemName: sample.channel.symbol)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(sample.label)
                                Text(sample.phrase).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .disabled(!AlertChannel.supported.contains(sample.channel))
                    .accessibilityIdentifier("sample-" + sample.rawValue)
                }
            } header: {
                Text("选择一条试试")
            } footer: {
                Text("默认安排在 2 至 3 分钟后，确认并保存才会生效。系统闹钟需要 iOS 26 或更高版本。每次只测一项，测完回「今日」删除。")
            }
            Section("如何判断") {
                Text("回到「今日」检查是否显示「已安排」。离开 App，先锁定手机测试，再保持手机解锁重测。普通通知可能只在一端提示。")
                Text("分别记下两端的文字、声音、触感和实际念出的内容。语音在手机上生成，手表能否朗读需要单独确认。")
                Text("隐藏详情时，提醒应显示「你有一项行程」，不应念出测试短句。停止闹钟后不会追加催促。")
            }
        }
        .navigationTitle("手表提醒测试")
        .navigationBarTitleDisplayMode(.inline)
    }
}
