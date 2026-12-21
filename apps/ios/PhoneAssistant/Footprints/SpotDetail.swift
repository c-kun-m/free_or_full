import SwiftUI
import MapKit

struct SpotLine: View {
    let summary: SpotSummary
    var distance: Double?
    private var spot: SavedSpot { summary.spot }
    var body: some View {
        HStack(spacing: 13) {
            Image(systemName: spot.kind.icon)
                .font(.body.weight(.semibold)).frame(width: 42,height: 42)
                .foregroundStyle(spot.kind.accent).background(spot.kind.accent.opacity(0.12), in: Circle())
            VStack(alignment: .leading, spacing: 5) {
                Text(spot.name).font(.headline).foregroundStyle(.primary).lineLimit(2)
                let context = [spot.city?.title,spot.kind.rawValue,summary.visited ? "到访 \(summary.visits) 次" : "想去",
                               distance.map(trailDistance)].compactMap { $0 }.joined(separator: " · ")
                Text(context).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                if !spot.address.isEmpty { Text(spot.address).lineLimit(1).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 0)
            if summary.mediaCount > 0 {
                Label(String(summary.mediaCount), systemImage: "photo.stack")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(.tertiary)
        }.contentShape(Rectangle()).padding(.vertical, 4)
    }
}

func trailDistance(_ meters: Double) -> String {
    if meters < 100 { return "直线 100 米内" }
    if meters < 1000 { return String(format: "直线约 %.0f 米", (meters / 10).rounded() * 10) }
    return String(format: "直线约 %.1f 公里", meters / 1_000)
}

struct SpotDetail: View {
    let id: UUID
    let showOnMap: (SavedSpot) -> Void
    @EnvironmentObject private var hub: FootprintHub
    @Environment(\.dismiss) private var dismiss
    @State private var notes = [TravelNote]()
    @State private var change: SavedSpot?
    @State private var draft: TravelNote?
    @State private var remove: TravelNote?
    @State private var deleting = false
    @State private var problem: String?
    @State private var working = false
    private var current: SpotSummary? { hub.snapshot.saved(id) }

    var body: some View {
        Group {
            if let current {
                List {
                    header(current)
                    Section("到访与笔记 · \(notes.count)") {
                        if notes.isEmpty {
                            Text("还没有记录。可以先写下想试的菜，或到店后再打卡。").foregroundStyle(.secondary).font(.subheadline)
                        }
                        ForEach(notes) { note in noteRow(note) }
                    }
                    Section {
                        Button("删除这个收藏", role: .destructive) { deleting = true }
                            .accessibilityIdentifier("deleteSpot")
                    } footer: {
                        Text("删除会同时移除这个地点的到访、文字与 App 保存的媒体副本。系统相册里的原件不受影响。")
                    }
                }.disabled(working)
            } else { ContentUnavailableView("地点已不存在", systemImage: "mappin.slash") }
        }
        .navigationTitle("收藏详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("完成") { dismiss() }.accessibilityIdentifier("closeSpot")
            }
            ToolbarItem(placement: .secondaryAction) {
                Button("编辑地点", systemImage: "pencil") { change = current?.spot }.accessibilityIdentifier("editSpot")
            }
        }
        .task { await load() }
        .sheet(item: $change) { spot in
            NavigationStack {
                SpotEditor(spot: spot) { _ in change = nil }
            }
        }
        .sheet(item: $draft) { value in
            NavigationStack {
                AppendNoteEditor(note: value, name: current?.spot.name ?? "") { Task { await load() } }
            }
        }
        .confirmationDialog("删除这个地点和全部 \(notes.count) 条记录？", isPresented: $deleting, titleVisibility: .visible) {
            Button("删除地点和附件", role: .destructive) {
                guard let spot = current?.spot else { return }
                working = true
                Task {
                    do { try await hub.store.remove(spot: spot); await hub.reload(); dismiss() }
                    catch { working = false; problem = error.localizedDescription }
                }
            }
        }
        .confirmationDialog("删除这条记录及其附件？", isPresented: Binding(
            get: { remove != nil }, set: { if !$0 { remove = nil } }), titleVisibility: .visible, presenting: remove) { row in
                Button("删除记录", role: .destructive) { removeNote(row) }
            }
        .alert("足迹提示", isPresented: trailProblem($problem)) { Button("好") {} } message: { Text(problem ?? "") }
    }

    @ViewBuilder private func header(_ row: SpotSummary) -> some View {
        let spot = row.spot
        Section {
            VStack(alignment: .leading, spacing: 12) {
                Label(spot.kind.rawValue + " · " + (spot.city?.title ?? "城市待补充"), systemImage: spot.kind.icon)
                    .font(.subheadline.weight(.semibold)).foregroundStyle(spot.kind.accent)
                Text(spot.name).font(.title2.bold()).textSelection(.enabled).accessibilityIdentifier("detailSpotName")
                if !spot.address.isEmpty { Text(spot.address).font(.subheadline).foregroundStyle(.secondary) }
                if !spot.tags.isEmpty {
                    Text(spot.tags.map { "#" + $0 }.joined(separator: "  ")).font(.footnote).foregroundStyle(.teal)
                }
                HStack {
                    Text(row.visited ? "去过 \(row.visits) 次" : "想去").font(.subheadline.bold())
                    Text(spot.savedAt.travelDate() + " 收藏")
                        .foregroundStyle(.secondary).font(.caption)
                }
                HStack {
                    Button("地图上查看", systemImage: "map") { showOnMap(spot) }.accessibilityIdentifier("spotOnMap")
                    Spacer()
                    Button("去这里", systemImage: "arrow.triangle.turn.up.right.diamond") {
                        if !MapPlaces.open(spot) { problem = "无法打开系统地图，仍可在足迹里查看位置。" }
                    }.accessibilityHint("打开系统地图")
                }.font(.subheadline).buttonStyle(.borderless)
            }.padding(.vertical, 6)
            HStack {
                Button(row.visited ? "又来一次" : "来过了", systemImage: "checkmark.circle") {
                    draft = TravelNote(spotID: id)
                }.buttonStyle(.borderedProminent).tint(.trailAction).foregroundStyle(.white)
                    .accessibilityIdentifier("anotherVisit")
                Button("加笔记", systemImage: "square.and.pencil") {
                    draft = TravelNote(spotID: id, visited: false)
                }.buttonStyle(.bordered).accessibilityIdentifier("appendTravelNote")
            }
        }
    }

    private func noteRow(_ note: TravelNote) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(note.visited ? "到访" : "笔记", systemImage: note.visited ? "checkmark.seal.fill" : "text.alignleft")
                    .foregroundStyle(.teal)
                Text(note.date.travelDate(time: true)).foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Button("编辑记录", systemImage: "pencil") { draft = note }
                    Button("删除记录", systemImage: "trash", role: .destructive) { remove = note }
                } label: { Image(systemName: "ellipsis.circle").frame(width: 30,height: 30).font(.body) }
                    .accessibilityLabel("管理记录")
            }.font(.caption)
            if !note.text.isEmpty { Text(note.text).textSelection(.enabled).accessibilityIdentifier("savedNoteText") }
            if !note.assets.isEmpty { TripGallery(assets: note.assets) }
        }.padding(.vertical, 4)
    }

    private func load() async {
        do { notes = try await hub.store.notes(at: id) }
        catch { problem = error.localizedDescription }
    }
    private func removeNote(_ note: TravelNote) {
        working = true
        Task {
            defer { working = false }
            do { try await hub.store.remove(note: note); await hub.reload(); await load() }
            catch { problem = error.localizedDescription }
        }
    }
}

struct CityDetail: View {
    let city: TrailCity
    let showCity: (TrailCity) -> Void
    @EnvironmentObject private var hub: FootprintHub
    @Environment(\.dismiss) private var dismiss
    @State private var notes = [TravelNote]()
    @State private var editing: TravelNote?
    @State private var removing: TravelNote?
    @State private var problem: String?
    private var spots: [SpotSummary] { hub.snapshot.spots.filter { $0.spot.city?.id == city.id } }

    var body: some View {
        List {
            Section {
                if let stamp = hub.snapshot.exactCity(city.id) {
                    LabeledContent("首次到访", value: stamp.first.travelDate())
                    LabeledContent("最近到访", value: stamp.last.travelDate())
                } else { Text("还没有确认到访这座城市。").foregroundStyle(.secondary) }
                Button("在地图查看收藏", systemImage: "map") { showCity(city) }
                    .accessibilityIdentifier("cityBookmarks")
            }
            Section("到访记录 · \(notes.count)") {
                ForEach(notes) { note in
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(note.date.travelDate(time: true))
                            if let id = note.spotID {
                                Text(hub.snapshot.saved(id)?.spot.name ?? "到店记录").font(.subheadline)
                            } else { Text(note.origin.rawValue).font(.caption).foregroundStyle(.secondary) }
                            if !note.text.isEmpty { Text(note.text).font(.footnote).foregroundStyle(.secondary) }
                        }
                        Spacer()
                        if note.spotID == nil {
                            Menu {
                                Button("更正", systemImage: "pencil") { editing = note }
                                Button("撤销到访", systemImage: "trash", role: .destructive) { removing = note }
                            } label: { Image(systemName: "ellipsis.circle").frame(width: 36, height: 36) }
                                .accessibilityLabel("管理到访")
                        }
                    }
                }
            }
            Section("收藏 · \(spots.count)") {
                ForEach(spots) { row in
                    NavigationLink {
                        SpotDetail(id: row.id) { _ in showCity(city) }
                    } label: { SpotLine(summary: row) }
                }
            }
            TripResearchLink(city: city)
        }
        .navigationTitle(city.title)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
        .onAppear { Task { await reload() } }
        .sheet(item: $editing) { note in
            NavigationStack { CityEditor(note: note) { Task { await reload() } } }
        }
        .confirmationDialog("撤销这次城市打卡？", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible, presenting: removing) { note in
                Button("撤销到访", role: .destructive) {
                    Task {
                        do { try await hub.store.remove(note: note); await hub.reload(); await reload() }
                        catch { problem = error.localizedDescription }
                    }
                }
            }
        .alert("足迹提示", isPresented: trailProblem($problem)) { Button("好") {} } message: { Text(problem ?? "") }
    }
    private func reload() async {
        do { notes = try await hub.store.visits(in: city.id) }
        catch { problem = error.localizedDescription }
    }
}

struct TripResearchLink: View {
    let city: TrailCity
    @EnvironmentObject private var model: AssistantModel
    @EnvironmentObject private var voice: VoiceController
    @State private var proposal: ResearchPrompt?
    var body: some View {
        Section {
            Button("为这座城市做一次调研", systemImage: "magnifyingglass") {
                let question = "查找\(city.title)旅行时值得关注的公共景点、交通信息和可核查的资料来源。"
                proposal = ResearchPrompt(method: "web", question: question, original: "")
            }.disabled(!model.isConnected || !model.hasMemory || model.api == nil)
        } footer: {
            Text(model.isConnected ?
                "先预览问题，确认后才交给电脑。不会附加坐标、收藏清单、笔记或媒体。" :
                "连接配对电脑后可使用。不会自动上传位置或发起研究。")
        }
        .onChange(of: model.connectionGeneration) { _, _ in proposal = nil }
        .onChange(of: model.isConnected) { _, value in if !value { proposal = nil } }
        .sheet(item: $proposal) { item in
            if let api = model.api { QuickResearch(item, api: api, voice: voice).environmentObject(model) }
        }
    }
}
