import SwiftUI

enum AddDestination: Hashable { case save, stamp }

struct PlaceFinder: View {
    @EnvironmentObject private var hub: FootprintHub
    @Environment(\.dismiss) private var dismiss
    let center: GeoPoint?
    var nearby = false
    var text = ""
    var stamped = false
    let completed: (GeoPoint, AddDestination) -> Void
    @State private var query: String
    @State private var request: String?
    @State private var results = [FoundPlace]()
    @State private var problem: String?
    @State private var busy = false
    @State private var firstSearch = true
    @State private var mode: AddDestination = .save
    @FocusState private var typing: Bool

    init(center: GeoPoint?, query: String = "", nearby: Bool = false, text: String = "",
         stamped: Bool = false, completed: @escaping (GeoPoint, AddDestination) -> Void) {
        self.center = center
        self.nearby = nearby
        self.text = text
        self.stamped = stamped
        self.completed = completed
        _query = State(initialValue: query)
        _mode = State(initialValue: stamped ? .stamp : .save)
    }

    var body: some View {
        List {
            Section {
                if !nearby {
                    Picker("添加方式", selection: $mode) {
                        Text("收藏地点").tag(AddDestination.save)
                        Text("补记城市").tag(AddDestination.stamp)
                    }.pickerStyle(.segmented)
                }
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(mode == .save ? "搜索店铺、景点或街道" : "搜索去过的城市", text: $query)
                        .focused($typing)
                        .autocorrectionDisabled().submitLabel(.search)
                        .accessibilityIdentifier("placeLookup")
                        .onSubmit { start() }
                    Button("搜索") { start() }.buttonStyle(.borderless)
                        .disabled(busy || (!nearby && query.trailTrimmed.isEmpty))
                        .accessibilityIdentifier("runPlaceSearch")
                }
            } footer: {
                Text(nearby ? "选择正确的分店，或只收藏这个坐标。不会自动把位置交给对话模型。" :
                        "搜索会使用 Apple 地图服务。没有网络时，可回地图长按选点或标记地图中心。")
            }
            if nearby, let center {
                Section {
                    NavigationLink {
                        editor(SavedSpot(name: "", point: center))
                    } label: {
                        Label("直接收藏这个位置", systemImage: "mappin.and.ellipse")
                    }.accessibilityIdentifier("saveCurrentPin")
                }
            }
            if busy { ProgressView("正在查找…") }
            if let problem {
                Text(problem).font(.subheadline).foregroundStyle(.secondary)
            }
            if !results.isEmpty {
                Section(nearby ? "附近的地点" : "搜索结果") {
                    ForEach(results) { found in
                        NavigationLink {
                            if mode == .stamp {
                                CityEditor(note: TravelNote(city: found.cityForEditing, point: found.point, origin: .manual)) {
                                    completed(found.point, .stamp)
                                }
                            } else { editor(found.spot) }
                        } label: {
                            VStack(alignment: .leading, spacing: 7) {
                                Label(found.name, systemImage: mode == .stamp ? "building.2" : found.kind.icon)
                                    .font(.headline)
                                if !found.address.isEmpty { Text(found.address).font(.caption).foregroundStyle(.secondary) }
                                if nearby, let center { Text(trailDistance(center.meters(to: found.point))).font(.caption).foregroundStyle(.teal) }
                                if let key = found.mapID, hub.snapshot.spots.contains(where: { $0.spot.mapID == key }) {
                                    Text("已收藏，可追加记录").font(.caption).foregroundStyle(.orange)
                                }
                            }.padding(.vertical, 5)
                        }.accessibilityIdentifier("foundPlace")
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .navigationTitle(nearby ? "核对位置" : "查找地点")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        .onAppear {
            if firstSearch {
                firstSearch = false
                if nearby || !query.trailTrimmed.isEmpty { start() }
            }
        }
        .onChange(of: query) { _, _ in request = nil; busy = false; results = []; problem = nil }
        .task(id: request) {
            guard let request else { return }
            do {
                let items = try await MapPlaces.search(request, near: center, nearbyOnly: nearby)
                guard !Task.isCancelled else { return }
                results = items
                if items.isEmpty { problem = "没有找到合适的地点，试试换个名称或直接选点。" }
            } catch {
                if Task.isCancelled { return }
                problem = "地图搜索暂时不可用。仍可手动选点，或稍后重试。"
            }
            busy = false
            self.request = nil
        }
    }

    private func start() {
        guard !busy, nearby || !query.trailTrimmed.isEmpty else { return }
        typing = false
        busy = true
        results = []
        problem = nil
        request = query.trailTrimmed
    }
    private func editor(_ place: SavedSpot) -> some View {
        SpotEditor(spot: place, text: text) { saved in completed(saved.point, .save) }
    }
}

struct FootprintSettings: View {
    @EnvironmentObject private var hub: FootprintHub
    @EnvironmentObject private var model: AssistantModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var ask = false
    var body: some View {
        Form {
            Section {
                Picker("城市打卡", selection: hub.preference(\.mode)) {
                    ForEach(CityMode.allCases) { Text($0.rawValue).tag($0) }
                }.accessibilityIdentifier("cityMode")
                if hub.prefs.mode != .manual {
                    Toggle("在后台发现新城市", isOn: Binding(
                        get: { hub.prefs.monitorVisits }, set: { on in
                            if on { ask = true }
                            else { hub.preference(\.monitorVisits).wrappedValue = false }
                        }
                    )).accessibilityIdentifier("backgroundVisits")
                }
                LabeledContent("系统定位", value: hub.permissionText)
                if hub.reduced && hub.authorized {
                    Text("当前为大致位置。已暂停新城市发现和附近推荐，仍可手动选点或搜索店名。").font(.caption)
                }
                if hub.prefs.monitorVisits && hub.auth != .authorizedAlways {
                    Text("后台发现还没有生效，需要系统始终允许定位。").font(.subheadline).foregroundStyle(.orange)
                    Button("请求后台定位权限") { hub.askForVisits() }
                }
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    Button("打开系统设置") { openURL(url) }
                }
            } header: { Text("我的城市") } footer: {
                Text(privacy)
            }
            Section {
                Toggle("附近有想去的店时建议我", isOn: hub.preference(\.nearbyAdvice))
                    .accessibilityIdentifier("enableNearbyAdvice")
                if hub.prefs.nearbyAdvice {
                    Stepper("附近范围 \(hub.prefs.radius) 米", value: hub.preference(\.radius), in: 200...2_000, step: 100)
                    Stepper("行程前 \(hub.prefs.freeMinutes) 分钟免打扰", value: hub.preference(\.freeMinutes),
                            in: 15...120, step: 15)
                }
                Toggle("有新的研究结果时提醒我", isOn: Binding(
                    get: { hub.prefs.researchAdvice && hub.prefs.researchBinding == model.bookBinding },
                    set: { enabled in
                        var updated = hub.prefs
                        updated.researchAdvice = enabled
                        updated.researchBinding = enabled ? model.bookBinding : nil
                        hub.apply(updated)
                    }))
                    .accessibilityIdentifier("enableGoalAdvice")
                    .disabled(!(hub.prefs.researchAdvice && hub.prefs.researchBinding == model.bookBinding) &&
                              (!model.isConnected || !model.supportsResearchNotices))
                if !model.supportsResearchNotices || !model.isConnected {
                    Text("连接支持成果提醒的新版电脑后可用。").font(.footnote).foregroundStyle(.secondary)
                }
                if hub.prefs.nearbyAdvice || hub.prefs.researchAdvice {
                    let allDay = hub.prefs.startHour == 0 && hub.prefs.endHour == 24
                    Button(allDay ? "恢复白天时段（9–21 点）" : "全天都可以建议我") {
                        var prefs = hub.prefs
                        prefs.startHour = allDay ? 9 : 0
                        prefs.endHour = allDay ? 21 : 24
                        hub.apply(prefs)
                    }.accessibilityIdentifier("toggleAdviceHours")
                    Stepper("从 \(hub.prefs.startHour) 点开始", value: hub.preference(\.startHour), in: 0...(hub.prefs.endHour - 1))
                    Stepper("到 \(hub.prefs.endHour) 点结束", value: hub.preference(\.endHour), in: (hub.prefs.startHour + 1)...24)
                }
            } header: { Text("管家的主动建议") } footer: {
                Text("仅在 App 内显示。附近推荐会在使用 App 时按需定位，每日最多一条。距离为直线距离，无法判断路况、排队与营业情况。研究提醒只读取已配对电脑上已有的新成果，不启动付费任务。")
            }
            Section("本机存储") {
                LabeledContent("点亮城市", value: String(hub.snapshot.cities.count))
                LabeledContent("收藏地点", value: String(hub.snapshot.spots.count))
                LabeledContent("图片和视频", value: String(hub.snapshot.mediaCount))
                Text("位置、文字和影像保存在这台设备，未接入账本备份或电脑同步。卸载前请自行保留需要的原件。使用地图搜索、地点解析和导航时会访问系统地图服务。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("足迹与主动建议")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        .alert("允许在后台发现城市？", isPresented: $ask) {
            Button("继续") { hub.preference(\.monitorVisits).wrappedValue = true }
            Button("取消", role: .cancel) {}
        } message: {
            Text("开启后，即使不打开小管家，系统也可能提供停留的位置和时间。城市解析会使用 Apple 地图。仅处理近 3 天的到访，不连续跟踪路线。可以随时关闭。")
        }
    }
    private var privacy: String {
        switch hub.prefs.mode {
        case .manual: "由你选择地点和时间。不会自动建议新城市，也不监听后台到访。"
        case .confirm: "定位或系统报告到访后先请你核对。关闭后台发现会清理待处理的系统到访，不影响已保存记录。"
        case .automatic: "需要开启后台发现。仅适用于开启后开始的到访。停留至少 20 分钟、精度在 200 米内且位置无冲突时才尝试自动点亮。事件可能延迟，换乘也可能误判，可在城市详情撤销。"
        }
    }
}
