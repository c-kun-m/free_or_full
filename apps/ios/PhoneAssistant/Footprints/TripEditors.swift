import SwiftUI

extension Color {
    static let trailAction = Color(uiColor: UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.20, green: 0.79, blue: 0.73, alpha: 1)
            : UIColor(red: 0.035, green: 0.415, blue: 0.40, alpha: 1)
    })
}

extension Date {
    func travelDate(time: Bool = false) -> String {
        let text = Date.FormatStyle().locale(Locale(identifier: "zh_CN")).year().month().day()
        return formatted(time ? text.hour().minute() : text)
    }
}

extension SpotKind {
    var accent: Color {
        switch self {
        case .food: .orange
        case .coffee: .brown
        case .fun: .indigo
        case .sight: .teal
        case .shop: .pink
        case .other: .blue
        }
    }
}

private struct CityFields: View {
    @Binding var city: TrailCity
    let required: Bool
    var body: some View {
        TextField(required ? "城市" : "城市（可稍后填写）", text: $city.name)
            .accessibilityIdentifier("trailCityName")
        DisclosureGroup("地区信息") {
            TextField("省、州（同名城市可填）", text: $city.province).accessibilityIdentifier("trailProvince")
            TextField("国家或地区二字代码", text: $city.country)
                .textInputAutocapitalization(.characters).autocorrectionDisabled()
            Text("例如 CN、JP、US。请确认这是地点实际所在的城市。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct PinSummary: View {
    let point: GeoPoint
    let locating: Bool
    var body: some View {
        HStack {
            Image(systemName: "mappin.and.ellipse").accessibilityHidden(true)
            Text(point.label).font(.caption.monospacedDigit()).accessibilityIdentifier("trailPinCoordinates")
            Spacer()
            if locating { ProgressView().controlSize(.small) }
        }.foregroundStyle(.secondary)
    }
}

private struct VisitControls: View {
    @ObservedObject var draft: TripDraft
    var body: some View {
        Section {
            Picker("到访状态", selection: $draft.note.visited) {
                Text("只收藏").tag(false)
                Text("来过了").tag(true)
            }.pickerStyle(.segmented).accessibilityIdentifier("spotVisited")
            if draft.note.visited {
                DatePicker("到访时间", selection: $draft.note.date, in: ...Date())
                    .environment(\.locale, Locale(identifier: "zh_CN"))
            }
        } footer: {
            Text(draft.note.visited ? "保存后计入这家店的到访次数。城市明确时，也会点亮城市。" : "保存在「想去」里，不会点亮城市。")
        }
    }
}

/// All three editors may be presented as a sheet or pushed by place search.
/// Keep cancellation in the editor so it cannot race an in-flight commit.
private struct TravelEditorExit: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    let changed: Bool
    let saving: Bool
    @State private var confirming = false

    func body(content: Content) -> some View {
        content
            .navigationBarBackButtonHidden(true)
            .interactiveDismissDisabled(changed || saving)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        if changed { confirming = true }
                        else { dismiss() }
                    }
                    .accessibilityIdentifier("cancelTripEdit")
                    .disabled(saving)
                }
            }
            .alert("放弃这次修改？", isPresented: $confirming) {
                Button("继续编辑", role: .cancel) {}
                Button("放弃修改", role: .destructive) { if !saving { dismiss() } }
            } message: {
                Text("还没有保存。放弃后，之前保存的内容仍会保留。")
            }
    }
}

struct SpotEditor: View {
    @EnvironmentObject private var hub: FootprintHub
    @State private var original: SavedSpot
    @State private var spot: SavedSpot
    @State private var city: TrailCity
    @State private var tags: String
    @StateObject private var draft: TripDraft
    @State private var resolving = false
    @State private var failed = false
    @State private var saving = false
    @State private var problem: String?
    @State private var duplicate: SpotSummary?
    let finished: (SavedSpot) -> Void

    init(spot: SavedSpot, text: String = "", visited: Bool = false, finished: @escaping (SavedSpot) -> Void) {
        _original = State(initialValue: spot)
        _spot = State(initialValue: spot)
        _city = State(initialValue: spot.city ?? TrailCity())
        _tags = State(initialValue: spot.tags.joined(separator: "，"))
        _draft = StateObject(wrappedValue: TripDraft(TravelNote(spotID: spot.id, visited: visited, text: text)))
        self.finished = finished
    }

    private var candidate: SavedSpot {
        var item = spot
        item.city = city.name.trailTrimmed.isEmpty ? nil : TrailCity(city.name, province: city.province, country: city.country)
        item.tags = tags.split(whereSeparator: { "，,、".contains($0) }).map { String($0).trailTrimmed }.filter { !$0.isEmpty }
        return item
    }
    private var includesNote: Bool {
        draft.note.visited || !draft.note.text.trailTrimmed.isEmpty || !draft.note.assets.isEmpty
    }
    private var changed: Bool {
        draft.changed || spot != original || city != (original.city ?? TrailCity()) ||
            tags != original.tags.joined(separator: "，")
    }

    var body: some View {
        Form {
            Section {
                TextField("给地点取个名字", text: $spot.name)
                    .font(.headline).accessibilityIdentifier("spotName")
                Picker("分类", selection: $spot.kind) {
                    ForEach(SpotKind.allCases) { kind in Label(kind.rawValue, systemImage: kind.icon).tag(kind) }
                }.accessibilityIdentifier("spotKind")
                TextField("标签，用逗号分开", text: $tags).accessibilityIdentifier("spotTags")
            }
            Section {
                CityFields(city: $city, required: false)
                TextField("地址或分店", text: $spot.address, axis: .vertical).lineLimit(1...3)
                    .accessibilityIdentifier("spotAddress")
                PinSummary(point: spot.point, locating: resolving)
                if failed { Text("地址暂时无法识别，仍可收藏这个点，稍后补充城市。").font(.caption).foregroundStyle(.secondary) }
            } header: { Text("所在位置") }
            if spot.revision == 0 {
                VisitControls(draft: draft)
                TripTextAndMedia(draft: draft)
            } else {
                Toggle("不再主动推荐这家店", isOn: $spot.muted)
            }
            if !tags.trailTrimmed.isEmpty && (candidate.tags.count > 12 || candidate.tags.contains { $0.count > 24 }) {
                Text("最多 12 个标签，每个最多 24 个字。").foregroundStyle(.orange)
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .disabled(saving)
        .modifier(TravelEditorExit(changed: changed, saving: saving))
        .navigationTitle(spot.revision == 0 ? "收藏地点" : "编辑地点")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(saving ? "保存中" : "保存") { confirm() }
                    .disabled(saving || draft.status != nil || !candidate.valid || (includesNote && !draft.note.valid))
                    .accessibilityIdentifier("saveSpot")
            }
        }
        .task {
            guard spot.revision == 0 && spot.city == nil else { return }
            resolving = true
            defer { resolving = false }
            let found = try? await MapPlaces.reverse(spot.point)
            if !Task.isCancelled && !saving {
                if city == TrailCity(), original.city == nil, let value = found?.city {
                    city = value
                    original.city = value
                    spot.city = value
                }
                if original.address.isEmpty && spot.address.isEmpty, let value = found?.address {
                    spot.address = value
                    original.address = value
                }
                failed = found?.city == nil
            }
        }
        .alert("没有保存", isPresented: trailProblem($problem)) { Button("好") {} } message: { Text(problem ?? "") }
        .confirmationDialog("附近已有同名收藏", isPresented: Binding(
            get: { duplicate != nil }, set: { if !$0 { duplicate = nil } }), titleVisibility: .visible, presenting: duplicate) { old in
                Button("追加到已有收藏") { save(existing: old.spot) }
                if old.spot.mapID == nil || old.spot.mapID != spot.mapID {
                    Button("是另一家分店，单独保存") { save() }
                }
                Button("继续编辑", role: .cancel) {}
            } message: { old in
                Text(old.spot.name + " · " + (old.spot.address.isEmpty ? old.spot.point.label : old.spot.address)
                     + "\n追加只保留本次到访、文字和附件，不覆盖已有店名、分类或地址。")
            }
    }

    private func confirm() {
        guard !saving else { return }
        if spot.revision == 0, let similar = hub.snapshot.spots.first(where: { $0.spot.resembles(candidate) }) {
            duplicate = similar
        } else { save() }
    }
    private func save(existing: SavedSpot? = nil) {
        guard !saving else { return }
        saving = true
        let item = existing ?? candidate
        var note = draft.note
        note.spotID = item.id
        Task {
            do {
                let saved: SavedSpot
                if existing != nil {
                    if includesNote { try await hub.store.saveNote(note, importing: draft.imported) }
                    saved = item
                } else {
                    saved = try await hub.store.saveSpot(item, note: includesNote ? note : nil, importing: draft.imported)
                }
                await hub.reload()
                finished(saved)
            } catch { problem = error.localizedDescription; saving = false }
        }
    }
}

func trailProblem(_ text: Binding<String?>) -> Binding<Bool> {
    Binding(get: { text.wrappedValue != nil }, set: { if !$0 { text.wrappedValue = nil } })
}

struct AppendNoteEditor: View {
    @EnvironmentObject private var hub: FootprintHub
    @Environment(\.dismiss) private var dismiss
    @StateObject private var draft: TripDraft
    @State private var saving = false
    @State private var problem: String?
    let name: String
    let finished: () -> Void

    init(note: TravelNote, name: String, finished: @escaping () -> Void) {
        self.name = name
        self.finished = finished
        _draft = StateObject(wrappedValue: TripDraft(note))
    }

    var body: some View {
        Form {
            Section {
                LabeledContent("地点", value: name)
                Toggle("这是一次到访", isOn: $draft.note.visited).accessibilityIdentifier("isTripVisit")
                DatePicker(draft.note.visited ? "到访时间" : "记录时间", selection: $draft.note.date, in: ...Date())
                    .environment(\.locale, Locale(identifier: "zh_CN"))
            }
            TripTextAndMedia(draft: draft)
        }.scrollDismissesKeyboard(.immediately).disabled(saving)
        .navigationTitle(draft.note.revision == 0 ? "追加记录" : "编辑记录")
        .navigationBarTitleDisplayMode(.inline)
        .modifier(TravelEditorExit(changed: draft.changed, saving: saving))
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    guard !saving, draft.status == nil else { return }
                    saving = true
                    Task {
                        do {
                            try await hub.store.saveNote(draft.note, importing: draft.imported)
                            await hub.reload()
                            finished()
                            dismiss()
                        } catch { saving = false; problem = error.localizedDescription }
                    }
                }.disabled(saving || draft.status != nil || !draft.note.valid)
                    .accessibilityIdentifier("saveNote")
            }
        }
        .alert("没有保存", isPresented: trailProblem($problem)) { Button("好") {} } message: { Text(problem ?? "") }
    }
}

struct CityEditor: View {
    @EnvironmentObject private var hub: FootprintHub
    @Environment(\.dismiss) private var dismiss
    @State private var original: TravelNote
    @State private var note: TravelNote
    @State private var city: TrailCity
    @State private var busy = false
    @State private var problem: String?
    @State private var resolving = false
    let evidence: ArrivalEvidence?
    let finished: () -> Void

    init(note: TravelNote, evidence: ArrivalEvidence? = nil, finished: @escaping () -> Void) {
        _original = State(initialValue: note)
        _note = State(initialValue: note)
        _city = State(initialValue: note.city ?? TrailCity())
        self.evidence = evidence
        self.finished = finished
    }

    var body: some View {
        Form {
            Section {
                CityFields(city: $city, required: true)
                DatePicker("到访时间", selection: $note.date, in: ...Date())
                    .environment(\.locale, Locale(identifier: "zh_CN"))
                if let p = note.point { PinSummary(point: p, locating: resolving) }
                if let evidence { Text(evidence.explanation).font(.footnote).foregroundStyle(.secondary) }
            } header: { Text("确认实际到访的城市") }
            if evidence == nil {
                Section("关于这次到访") {
                    TextField("留下一句话（可选）", text: $note.text, axis: .vertical).lineLimit(2...6)
                }
            }
        }
        .scrollDismissesKeyboard(.immediately)
        .disabled(busy)
        .navigationTitle(note.revision > 0 ? "更正到访" : "城市打卡")
        .navigationBarTitleDisplayMode(.inline)
        .modifier(TravelEditorExit(changed: original != note || city != (original.city ?? TrailCity()), saving: busy))
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(note.revision > 0 ? "保存" : "确认到访") { save() }
                    .accessibilityIdentifier("confirmCity").disabled(busy || !city.valid || !note.text.legalTrailText(5_000))
            }
        }
        .task {
            guard let p = note.point, note.city == nil else { return }
            resolving = true
            if let found = try? await MapPlaces.reverse(p), let value = found.city, city == TrailCity(),
               !busy, !Task.isCancelled {
                city = value
                original.city = value
                note.city = value
            }
            resolving = false
        }
        .alert("没有保存", isPresented: trailProblem($problem)) { Button("好") {} } message: { Text(problem ?? "") }
    }

    private func save() {
        guard !busy else { return }
        busy = true
        let normalized = TrailCity(city.name, province: city.province, country: city.country)
        var record = note
        record.city = normalized
        Task {
            do {
                if let evidence { try await hub.store.confirm(evidence, as: normalized, date: record.date) }
                else { try await hub.store.saveNote(record) }
                await hub.reload()
                finished()
                dismiss()
            } catch { problem = error.localizedDescription; busy = false }
        }
    }
}
