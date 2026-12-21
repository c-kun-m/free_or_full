import SwiftUI
import MapKit

private enum MapPanel: Identifiable {
    case search(String, Bool), nearby(GeoPoint), add(GeoPoint), spot(UUID), city(TrailCity)
    case stamp(GeoPoint, ArrivalEvidence?), group([FootprintMarker]), settings
    var id: String {
        switch self {
        case .search: "search"
        case .nearby: "nearby"
        case .add: "add"
        case .spot(let id): "spot-" + id.uuidString
        case .city(let city): "city-" + city.id
        case .stamp: "stamp"
        case .group: "group"
        case .settings: "settings"
        }
    }
}

struct FootprintHomeLink: View {
    @EnvironmentObject private var hub: FootprintHub
    var body: some View {
        NavigationLink(value: TodayDestination.footprints(.map())) {
            HStack(spacing: 12) {
                Image(systemName: "map.fill").font(.title3).foregroundStyle(.white)
                    .frame(width: 40,height: 40)
                    .background(.linearGradient(colors: [.teal, Color(red: 0.08, green: 0.43, blue: 0.40)],
                                                startPoint: .topLeading, endPoint: .bottomTrailing),
                                in: RoundedRectangle(cornerRadius: 12))
                VStack(alignment: .leading, spacing: 3) {
                    Text("足迹地图").font(.headline)
                    if !hub.snapshot.pending.isEmpty {
                        Text("\(hub.snapshot.pending.count) 座城市待核对").font(.caption).foregroundStyle(.orange)
                    } else if hub.snapshot.cities.isEmpty && hub.snapshot.spots.isEmpty {
                        Text("点亮城市，收藏喜欢的地方").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("\(hub.snapshot.cities.count) 个城市 · \(hub.snapshot.spots.count) 个收藏地点")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }.padding(.vertical, 2)
        }.accessibilityIdentifier("openFootprintMap")
    }
}

struct FootprintMap: View {
    let initial: FootprintRequest
    @EnvironmentObject private var hub: FootprintHub
    @State private var position = MapCameraPosition.region(MarkerLayout.overview([]))
    @State private var region: MKCoordinateRegion?
    @State private var panel: MapPanel?
    @State private var filtering = TrailFilter()
    @State private var inList = false
    @State private var cities = false
    @State private var began = false
    @State private var choosing = false
    @State private var pinMenu = false
    @State private var selectedPoint: GeoPoint?
    @State private var pendingText = ""
    @State private var discardPending = false
    @State private var now = Date()
    @State private var window: VisitWindow?
    @State private var report: VisitWindowRequest.Response?

    init(initial: FootprintRequest) {
        self.initial = initial
        if case .review(let period) = initial { _window = State(initialValue: period) }
    }

    private static let empty = TrailSnapshot()
    private var reportRequest: VisitWindowRequest? {
        guard hub.active, let window else { return nil }
        return VisitWindowRequest(window: window, snapshot: hub.snapshot.id)
    }
    private var matching: VisitWindowRequest.Response? {
        guard let report, report.request == reportRequest else { return nil }
        return report
    }
    // A slow refresh or an edit must never flash all-time results in place
    // of a filtered answer. Keep advice and edits on the full store.
    private var display: TrailSnapshot {
        window == nil ? hub.snapshot : matching?.data ?? Self.empty
    }

    @State private var noteResult: TrailNoteLookup.Result?
    private var noteRequest: TrailNoteLookup? {
        guard let data = window == nil ? hub.snapshot : matching?.data else { return nil }
        return TrailNoteLookup(filtering.term, in: data, active: hub.active)
    }
    private var noteMatches: TrailNoteLookup.Result? {
        noteResult?.request == noteRequest ? noteResult : nil
    }
    private var visible: [SpotSummary] {
        filtering.apply(display.spots, fix: hub.fix, now: now, notes: noteMatches?.spots ?? [])
    }
    private var marks: [CityStamp] {
        guard filtering.kind == nil && filtering.status == .all && filtering.term.isEmpty && !filtering.nearby else { return [] }
        return display.cities.filter { filtering.includes($0.city) }
    }
    private var center: GeoPoint? { region.map { GeoPoint($0.center) } ?? hub.fix?.point }
    private var nearbyValid: Bool { hub.fix?.usable(at: now) == true }
    private var locationStatus: String {
        if hub.locating { return "正在定位" }
        guard hub.authorized, let fix = hub.fix, fix.usable(at: now, within: 120, radius: 50_000) else {
            return hub.permissionText
        }
        guard let region, GeoPoint(region.center).meters(to: fix.point) < 100,
              abs(region.span.latitudeDelta) < 0.1 else { return "已获取位置" }
        return "已定位到当前位置"
    }

    var body: some View {
        let results = visible
        VStack(spacing: 0) {
            if let window {
                VisitWindowBar(window: window, response: matching, choose: selectPeriod) {
                    Task { await hub.reload() }
                }
            }
            if !inList || !cities { filters }
            if inList { inventory(results) } else { map(results) }
        }
        .navigationTitle("足迹地图")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button { panel = .search("", false) } label: { Image(systemName: "magnifyingglass") }
                    .accessibilityLabel("搜索店铺或地点").accessibilityIdentifier("lookupPlace")
                Button { cities = false; resetMode() } label: {
                    Image(systemName: inList ? "map" : "list.bullet")
                }.accessibilityLabel(inList ? "显示地图" : "打开足迹清单").accessibilityIdentifier("switchTrailMode")
                Button { panel = .settings } label: { Image(systemName: "slider.horizontal.3") }
                    .accessibilityLabel("足迹设置").accessibilityIdentifier("footprintSettings")
            }
        }
        .sheet(item: $panel) { screen in
            NavigationStack { content(for: screen) }
        }
        .confirmationDialog("选择这个位置", isPresented: $pinMenu, titleVisibility: .visible) {
            Button("收藏地点") { if let point = selectedPoint { panel = .add(point) } }
            Button("记录城市到访") { if let point = selectedPoint { panel = .stamp(point, nil) } }
            Button("取消", role: .cancel) {}
        }
        .alert("放弃这句备注？", isPresented: $discardPending) {
            Button("继续保留", role: .cancel) {}
            Button("放弃备注", role: .destructive) { pendingText = "" }
        }
        .task {
            if !began { began = true; await prepare() }
        }
        .task(id: noteRequest) { await findNotes(noteRequest) }
        .task(id: reportRequest) { await loadReport(reportRequest) }
        .onChange(of: hub.response?.id) { _, _ in handleLocation() }
        .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { date in
            if filtering.nearby || hub.fix != nil { now = date }
        }
        .onDisappear {
            hub.response = nil
            if hub.locating { hub.cancelFix() }
        }
    }

    private func selectPeriod(_ value: VisitWindow?) {
        guard window != value else { return }
        choosing = false
        if filtering.status != .all { filtering.status = .all }
        window = value
        if value == nil && !inList { overview() }
    }

    private func loadReport(_ request: VisitWindowRequest?) async {
        guard !Task.isCancelled else { return }
        report = nil
        guard let request else { return }
        let data = try? await hub.store.visits(during: request.window)
        guard !Task.isCancelled, request == reportRequest else { return }
        report = .init(request: request, data: data)
        if !inList { overview() }
    }

    private func findNotes(_ request: TrailNoteLookup?) async {
        noteResult = nil
        guard let request else { return }
        do {
            try await Task.sleep(for: .milliseconds(160))
            let matches = try await request.execute(in: hub.store)
            guard !Task.isCancelled, request == noteRequest else { return }
            noteResult = matches
            if !inList { overview() }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, request == noteRequest else { return }
            noteResult = .init(request: request, spots: [], failed: true)
        }
    }

    private func resetMode() {
        choosing = false
        inList.toggle()
        if !inList { overview() }
    }

    @ViewBuilder private func content(for screen: MapPanel) -> some View {
        switch screen {
        case .search(let query, let stamped):
            PlaceFinder(center: center, query: query, text: pendingText, stamped: stamped, completed: didSave)
        case .nearby(let point):
            PlaceFinder(center: point, nearby: true, text: pendingText, completed: didSave)
        case .add(let point):
            SpotEditor(spot: SavedSpot(name: "", point: point), text: pendingText) { saved in didSave(saved.point, .save) }
        case .spot(let id):
            SpotDetail(id: id) { saved in
                panel = nil; filtering = TrailFilter(); inList = false; focus(saved.point)
            }
        case .city(let city):
            CityDetail(city: city, showCity: showCity)
        case .group(let markers): markerList(markers)
        case .stamp(let point, let evidence):
            CityEditor(note: TravelNote(date: evidence?.arrival ?? Date(), city: evidence?.city,
                                        point: point, origin: evidence == nil ? .manual : .confirmed), evidence: evidence) {
                didSave(point, .stamp)
            }
        case .settings: FootprintSettings()
        }
    }

    private func showCity(_ city: TrailCity) {
        panel = nil
        inList = false
        filtering = TrailFilter(city: city.title, cityID: city.id)
        overview()
    }

    // At the same coordinates further zoom cannot separate multiple shops.
    // Resolve the original IDs again so deletions do not leave stale rows.
    private func markerList(_ markers: [FootprintMarker]) -> some View {
        let byID = Dictionary(uniqueKeysWithValues: display.spots.map { ($0.id, $0) })
        return List(markers) { pin in
            switch pin.target {
            case .place(let id):
                if let row = byID[id] {
                    NavigationLink {
                        SpotDetail(id: id) { saved in
                            panel = nil; filtering = TrailFilter(); inList = false; focus(saved.point)
                        }
                    } label: { SpotLine(summary: row) }
                }
            case .city(let city):
                NavigationLink {
                    CityDetail(city: city, showCity: showCity)
                } label: { Label(pin.caption, systemImage: pin.symbol) }
            case .cluster: EmptyView()
            }
        }
        .navigationTitle("这里的足迹")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { panel = nil } } }
    }

    private var filters: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 7) {
                if !inList, !filtering.term.trailTrimmed.isEmpty {
                    chip(String(filtering.term.prefix(16)), icon: "xmark", on: true) { filtering.term = "" }
                }
                if !filtering.city.isEmpty {
                    chip(filtering.city, icon: "xmark", on: true) { filtering.city = ""; filtering.cityID = nil }
                }
                chip("全部", on: !filtering.narrowed) { filtering = TrailFilter() }
                if window == nil {
                    VisitWindowMenu(selection: nil) { selectPeriod($0) }
                    chip("想去", icon: "bookmark", on: filtering.status == .wish) {
                        filtering.status = filtering.status == .wish ? .all : .wish
                    }
                    chip("去过", icon: "checkmark.circle", on: filtering.status == .visited) {
                        filtering.status = filtering.status == .visited ? .all : .visited
                    }
                }
                chip("附近", icon: "location", on: filtering.nearby) {
                    filtering.nearby.toggle()
                    if filtering.nearby { hub.locate(.nearby) }
                }
                ForEach(SpotKind.allCases) { kind in
                    chip(kind.rawValue, icon: kind.icon, on: filtering.kind == kind) {
                        filtering.kind = filtering.kind == kind ? nil : kind
                    }
                }
            }.padding(.horizontal, 14).padding(.vertical, 9)
        }.scrollIndicators(.hidden)
    }

    private func chip(_ label: String, icon: String? = nil, on: Bool, action: @escaping () -> Void) -> some View {
        Button {
            action()
            if !inList { overview() }
        } label: {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).font(.caption) }
                Text(label).font(.subheadline.weight(.medium))
            }
            .padding(.horizontal, 12).frame(minHeight: 34)
            .foregroundStyle(on ? Color.white : .primary)
            .background(on ? Color(red: 0.04, green: 0.43, blue: 0.41) : Color(uiColor: .secondarySystemFill), in: Capsule())
        }.accessibilityAddTraits(on ? .isSelected : [])
    }

    private func map(_ visible: [SpotSummary]) -> some View {
        let pins = MarkerLayout.markers(for: visible, stamps: marks, region: region, useCities: !filtering.narrowed)
        return MapReader { proxy in
            Map(position: $position) {
                if let sample = hub.fix, sample.usable(at: now, within: 300, radius: 1_000) {
                    Annotation("当前位置", coordinate: sample.point.coordinate) {
                        Circle().fill(.blue).stroke(.white, lineWidth: 3).frame(width: 17,height: 17)
                            .shadow(radius: 2).accessibilityLabel("最近一次定位")
                    }.annotationTitles(.hidden)
                }
                ForEach(pins) { marker in
                    Annotation(marker.title, coordinate: marker.point.coordinate, anchor: .bottom) {
                        FootprintPin(marker: marker) { activate(marker) }
                    }.annotationTitles(.hidden)
                }
            }
            .mapStyle(.standard(elevation: .flat, emphasis: .muted))
            .onMapCameraChange(frequency: .onEnd) { context in region = context.region }
            .gesture(MapHold { location in
                if let coordinate = proxy.convert(location, from: .local) {
                    let point = GeoPoint(coordinate)
                    if point.valid { selectedPoint = point; pinMenu = true; choosing = false }
                }
            })
            .overlay {
                if choosing {
                    Image(systemName: "mappin.circle.fill").font(.system(size: 42, weight: .semibold))
                        .symbolRenderingMode(.palette).foregroundStyle(.white, .teal).shadow(radius: 3)
                        .offset(y: -20).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .top) { messageBar.padding(12) }
            .overlay(alignment: .bottomTrailing) { mapControls.padding(.trailing, 12).padding(.bottom, 30) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar(visible) }
    }

    @ViewBuilder private var messageBar: some View {
        if let issue = hub.issue {
            banner(issue, icon: "exclamationmark.circle.fill") { hub.issue = nil }
        } else if let notice = hub.notice {
            banner(notice, icon: "checkmark.circle.fill") { hub.notice = nil }
        } else if filtering.nearby && !nearbyValid && !hub.locating {
            Button("最近的定位不可用，重新定位") { hub.locate(.nearby) }
                .buttonStyle(.borderedProminent).tint(.teal)
        } else if let pending = display.pending.first, let city = pending.city, !choosing {
            HStack {
                Button {
                    panel = .stamp(pending.point, pending)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("来过\(city.title)？").font(.headline)
                        Text("核对并点亮这座城市").font(.caption).foregroundStyle(.secondary)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.tint(.primary).accessibilityIdentifier("pendingCity")
                Button("忽略") { ignore(pending) }.font(.subheadline)
            }.padding(13).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private func banner(_ text: String, icon: String, close: @escaping () -> Void) -> some View {
        HStack {
            Label(text, systemImage: icon).font(.footnote)
            Spacer()
            Button("关闭", systemImage: "xmark", action: close).labelStyle(.iconOnly)
        }.padding(12).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var mapControls: some View {
        VStack(spacing: 12) {
            Button { overview() } label: {
                Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 44, height: 44)
            }.accessibilityLabel("查看全部标记")
            Button { hub.locate(.center) } label: {
                Group {
                    if hub.locating { ProgressView() }
                    else { Image(systemName: "location.fill") }
                }.frame(width: 44, height: 44)
            }
            .accessibilityLabel("定位到我").accessibilityValue(locationStatus).accessibilityIdentifier("locateOnMap")
        }.foregroundStyle(.primary).background(.regularMaterial, in: Capsule())
            .shadow(color: .black.opacity(0.1), radius: 5)
    }

    private func bottomBar(_ visible: [SpotSummary]) -> some View {
        VStack(spacing: 10) {
            if !pendingText.isEmpty {
                HStack {
                    Label("备注已保留，选好地点后一起保存", systemImage: "note.text")
                        .font(.footnote).accessibilityIdentifier("pendingTripNote")
                    Spacer()
                    Button("放弃备注", systemImage: "xmark") { discardPending = true }
                        .labelStyle(.iconOnly).disabled(hub.locating)
                }
            }
            if choosing {
                Text("拖动地图，让标记对准想收藏的位置").font(.subheadline)
                HStack {
                    Button("取消") { choosing = false }.buttonStyle(.bordered)
                    Button("收藏选中位置", systemImage: "mappin.and.ellipse") {
                        if let center { choosing = false; panel = .add(center) }
                    }.buttonStyle(.borderedProminent).disabled(center == nil)
                        .accessibilityIdentifier("saveMapCenter")
                }
            } else {
                HStack {
                    Button { cities = true; inList = true } label: {
                        Label("\(display.cities.count) 座城市", systemImage: "flag.fill")
                    }.accessibilityIdentifier("cityCount")
                    Spacer()
                    Button { cities = false; inList = true } label: {
                        Label("\(visible.count) 个收藏", systemImage: "bookmark.fill")
                    }.accessibilityIdentifier("spotCount")
                    if filtering.narrowed {
                        Button("重置") { filtering = TrailFilter(); overview() }.accessibilityIdentifier("resetTrailFilters")
                    }
                }.font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                HStack(spacing: 8) {
                    Button { hub.locate(.newSpot) } label: {
                        Label("收藏这里", systemImage: "plus").frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent).accessibilityIdentifier("saveHere")
                    Button { choosing = true } label: {
                        Label("选点", systemImage: "scope")
                    }.buttonStyle(.bordered).accessibilityIdentifier("selectMapPoint")
                    Menu {
                        Button("打卡当前城市", systemImage: "location") { hub.locate(.checkIn) }
                        Button("搜索城市补记", systemImage: "magnifyingglass") { panel = .search("", true) }
                        Button("打卡地图中心", systemImage: "mappin") {
                            if let center { panel = .stamp(center, nil) }
                        }.disabled(center == nil)
                    } label: {
                        Label("打卡", systemImage: "flag").padding(.horizontal, 8).frame(minHeight: 38)
                    }.background(Color.teal.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                        .accessibilityIdentifier("manualCity")
                }.font(.subheadline.weight(.semibold)).tint(.trailAction)
            }
            if filtering.nearby { Text("只显示最近定位周围直线 2 公里内的收藏").font(.caption).foregroundStyle(.secondary) }
            else if window != nil && !choosing {
                Text("仅显示期间到访。打开详情可查看全部记录。").font(.caption).foregroundStyle(.secondary)
            } else if hub.snapshot.spots.isEmpty && !choosing {
                Text("长按地图选点，也可搜索店名。空心为想去，实心为去过。").font(.caption).foregroundStyle(.secondary)
            } else if filtering.narrowed && visible.isEmpty && !choosing {
                Text("没有匹配的收藏，试试重置筛选。").font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.horizontal, 16).padding(.vertical, 12).background(.regularMaterial)
    }

    private func inventory(_ visible: [SpotSummary]) -> some View {
        List {
            Section {
                Picker("足迹清单", selection: $cities) {
                    Text("收藏地点").tag(false)
                    Text("去过的城市").tag(true)
                }.pickerStyle(.segmented)
                if !cities {
                    TextField("搜店名、地址、标签或笔记", text: $filtering.term).autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .onChange(of: filtering.term) { _, term in
                            if term.unicodeScalars.count > 120 { filtering.term = String(term.unicodeScalars.prefix(120)) }
                        }
                        .accessibilityIdentifier("filterSavedSpots")
                    if noteRequest != nil && noteMatches == nil {
                        ProgressView("正在查找本机笔记").font(.caption)
                    } else if noteMatches?.failed == true {
                        Text("暂时无法搜索笔记。下方只显示地点、地址和标签的匹配结果。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if cities {
                if !display.pending.isEmpty {
                    Section("待核对") {
                        ForEach(display.pending) { arrival in
                            Button {
                                panel = .stamp(arrival.point, arrival)
                            } label: { Label(arrival.city?.title ?? "手动填写城市", systemImage: "questionmark.circle") }
                                .swipeActions { Button("忽略") { ignore(arrival) } }
                        }
                    }
                }
                Section((window == nil ? "已点亮" : "期间到访") + " · \(display.cities.count)") {
                    ForEach(display.cities) { stamp in
                        Button { panel = .city(stamp.city) } label: {
                            HStack {
                                Label(stamp.city.title, systemImage: "flag.fill").font(.headline).foregroundStyle(.teal)
                                Spacer()
                                VStack(alignment: .trailing) {
                                    Text((window == nil ? "首次 " : "期间最早 ") + stamp.first.travelDate())
                                    Text("\(stamp.count) 条到访记录")
                                }.font(.caption).foregroundStyle(.secondary)
                            }.padding(.vertical, 6).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityIdentifier("visitedCity")
                    }
                    Button("补记城市", systemImage: "plus") { panel = .search("", true) }
                }
            } else {
                if filtering.nearby && !nearbyValid {
                    Button("重新定位查看附近的收藏") { hub.locate(.nearby) }
                }
                Section("收藏 · \(visible.count)") {
                    if visible.isEmpty && (noteRequest == nil || noteMatches != nil) {
                        ContentUnavailableView(filtering.narrowed ? "没有匹配的地点" :
                            window == nil ? "还没有收藏" : "这段时间没有去过的收藏地点", systemImage: "bookmark")
                        if filtering.narrowed { Button("重置筛选") { filtering = TrailFilter() } }
                    }
                    ForEach(visible) { row in
                        Button { panel = .spot(row.id) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                SpotLine(summary: row, distance: nearbyValid ? hub.fix?.point.meters(to: row.spot.point) : nil)
                                if noteMatches?.spots.contains(row.id) == true {
                                    Label("笔记匹配", systemImage: "text.magnifyingglass")
                                        .font(.caption).foregroundStyle(Color.trailAction)
                                }
                            }
                        }.buttonStyle(.plain).accessibilityIdentifier("savedPlace")
                    }
                }
            }
        }
    }

    private func prepare() async {
        await hub.reload()
        guard !Task.isCancelled else { return }
        switch initial {
        case .review:
            // The initial period was installed before the first render.
            // Opening a historical report never requests a fresh location.
            break
        case .map(let filter):
            filtering = filter
            if !filter.term.isEmpty { inList = true }
            overview()
            if filter.nearby { hub.locate(.nearby) }
            else if hub.authorized && hub.prefs.mode != .manual && !filter.narrowed && !hub.locating {
                hub.locate(hub.snapshot.spots.isEmpty && hub.snapshot.cities.isEmpty ? .center : .quiet)
            }
        case .newHere(let text):
            pendingText = text
            overview()
            hub.locate(.newSpot)
        case .checkIn: overview(); hub.locate(.checkIn)
        case .savedCities: cities = true; inList = true
        case .city(let id):
            if let city = hub.snapshot.exactCity(id) { focus(city.point); panel = .city(city.city) }
            else { overview(); hub.notice = "城市记录已经变更，请重新查询。" }
        case .spot(let id):
            if let spot = hub.snapshot.saved(id)?.spot { focus(spot.point); panel = .spot(id) }
            else { overview() }
        case .search(let q): overview(); panel = .search(q, false)
        case .arrival(let id):
            if let match = hub.snapshot.pending.first(where: { $0.id == id }) {
                focus(match.point); panel = .stamp(match.point, match)
            } else { overview() }
        }
    }

    private func handleLocation() {
        guard let result = hub.response else { return }
        hub.response = nil
        now = Date()
        focus(result.sample.point, meters: max(1_300, result.sample.accuracy * 3))
        switch result.purpose {
        case .center, .quiet: break
        case .nearby:
            if nearbyValid { focus(result.sample.point, meters: 5_500) }
        case .newSpot:
            if result.sample.usable(at: now) { panel = .nearby(result.sample.point) }
            else { hub.issue = "位置精度不足以判断门店，请搜索店名或在地图上选点。" }
        case .checkIn:
            if result.sample.usable(at: now, radius: 2_000) { panel = .stamp(result.sample.point, nil) }
            else { hub.issue = "当前位置范围太大，请手动选点或搜索城市补记。" }
        }
    }

    private func ignore(_ item: ArrivalEvidence) {
        Task {
            do { try await hub.store.dismiss(item); await hub.reload() }
            catch { hub.issue = error.localizedDescription }
        }
    }
    private func didSave(_ point: GeoPoint, _ destination: AddDestination) {
        if destination == .save { pendingText = "" }
        panel = nil
        inList = false
        choosing = false
        window = nil
        filtering = TrailFilter()
        focus(point)
    }
    private func overview() {
        let points = visible.map(\.spot.point) + marks.map(\.point)
        if !points.isEmpty || region == nil { position = .region(MarkerLayout.overview(points)) }
    }
    private func focus(_ point: GeoPoint, meters: Double = 1_600) {
        position = .region(MKCoordinateRegion(center: point.coordinate, latitudinalMeters: meters, longitudinalMeters: meters))
    }
    private func activate(_ marker: FootprintMarker) {
        switch marker.target {
        case .place(let id): panel = .spot(id)
        case .city(let city): panel = .city(city)
        case .cluster(let group):
            if (region?.span.latitudeDelta ?? 1) < 0.003 ||
                group.allSatisfy({ $0.point.meters(to: marker.point) <= 35 }) { panel = .group(group) }
            else { focus(marker.point, meters: max(55, (region?.span.latitudeDelta ?? 1) * 24_000)) }
        }
    }
}
