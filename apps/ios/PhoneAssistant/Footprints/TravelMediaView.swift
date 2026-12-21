import SwiftUI
import PhotosUI
import AVKit

@MainActor
final class TripDraft: ObservableObject {
    let original: TravelNote
    @Published var note: TravelNote
    private(set) var imported = [ImportedAsset]()
    @Published private(set) var status: String?
    @Published var problem: String?
    private var importer: Task<Void, Never>?
    init(_ note: TravelNote) { original = note; self.note = note }
    var changed: Bool { note != original || status != nil }
    deinit {
        importer?.cancel()
        for item in imported { item.discard() }
    }

    func add(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty, status == nil else { return }
        guard note.assets.count + items.count <= 12 else { problem = "每条记录最多添加 12 个附件。"; return }
        problem = nil
        status = "正在导入…"
        importer = Task { [weak self] in
            var errors = 0
            for (index, item) in items.enumerated() {
                if Task.isCancelled || self == nil { break }
                self?.status = "正在导入 \(index + 1) / \(items.count)"
                do {
                    let copy = try await TripImport.load(item)
                    guard let self, !Task.isCancelled else { copy.discard(); break }
                    imported.append(copy)
                    note.assets.append(copy.asset)
                } catch { if !Task.isCancelled { errors += 1 } }
            }
            if errors > 0 {
                self?.problem = "\(errors) 个文件未能导入。请检查是否已从 iCloud 下载、文件格式与大小，或手机剩余空间。可重新选择，已导入的内容仍在草稿中。"
            }
            self?.status = nil
            self?.importer = nil
        }
    }

    func stop() { importer?.cancel() }
    func remove(_ asset: TripAsset) {
        imported.first { $0.id == asset.id }?.discard()
        imported.removeAll { $0.id == asset.id }
        note.assets.removeAll { $0.id == asset.id }
    }
    func directory(_ asset: TripAsset) -> URL {
        imported.first { $0.id == asset.id }?.directory ?? FootprintStore.shared.directory(asset.id)
    }
}

struct TripTextAndMedia: View {
    @ObservedObject var draft: TripDraft
    @State private var selection = [PhotosPickerItem]()

    var body: some View {
        Section {
            TextField("记下喜欢的菜、好玩的事或下次想试的…", text: $draft.note.text, axis: .vertical)
                .lineLimit(3...7).accessibilityIdentifier("travelNote")
            if draft.note.text.unicodeScalars.count > 4_500 {
                Text("\(draft.note.text.unicodeScalars.count) / 5000")
                    .font(.caption).foregroundStyle(draft.note.text.legalTrailText(5_000) ? Color.secondary : .red)
            }
            if !draft.note.assets.isEmpty {
                TripGallery(assets: draft.note.assets, folder: draft.directory, removing: draft.remove)
                    .disabled(draft.status != nil)
            }
            if let status = draft.status {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(status).font(.subheadline)
                    Spacer()
                    Button("取消导入") { draft.stop() }.buttonStyle(.borderless)
                }
            } else if draft.note.assets.count < 12 {
                PhotosPicker(selection: $selection, maxSelectionCount: 12 - draft.note.assets.count,
                             selectionBehavior: .ordered, matching: .any(of: [.images, .videos]),
                             preferredItemEncoding: .current) {
                    Label("选择照片或视频", systemImage: "photo.on.rectangle.angled")
                }.accessibilityIdentifier("chooseTripMedia")
            }
            if let error = draft.problem {
                Text(error).foregroundStyle(.orange).font(.footnote)
            }
        } header: {
            Text("文字与影像")
        } footer: {
            Text("最多 12 个附件。每张图片不超过 30 MB，每段视频不超过 200 MB。只存入这台手机的 App，不随账本备份或同步。")
        }
        .onChange(of: selection) { _, items in
            if !items.isEmpty { draft.add(items); selection = [] }
        }
    }
}

struct TripThumbnail: View {
    let url: URL
    var pixels = 288
    @State private var decoded: CGImage?
    @State private var failed = false
    var body: some View {
        ZStack {
            Color(uiColor: .secondarySystemFill)
            if let decoded { Image(decorative: decoded, scale: 1).resizable().scaledToFill() }
            else if failed { Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary) }
            else { ProgressView().controlSize(.small) }
        }.task(id: url) {
            decoded = nil
            failed = false
            let path = url, size = pixels
            let result = await Task.detached(priority: .userInitiated) { TripImages.read(path, pixels: size) }.value
            if !Task.isCancelled { decoded = result; failed = result == nil }
        }
    }
}

struct TripGallery: View {
    let assets: [TripAsset]
    var folder: (TripAsset) -> URL = { FootprintStore.shared.directory($0.id) }
    var removing: ((TripAsset) -> Void)?
    @State private var viewing: TripAsset?

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 10) {
                ForEach(assets) { asset in
                    Button {
                        viewing = asset
                    } label: {
                        TripThumbnail(url: asset.thumbnail(in: folder(asset)))
                            .frame(width: 104, height: 104)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                            .overlay(alignment: .bottomLeading) {
                                if asset.kind == .movie {
                                    Label(asset.length, systemImage: "play.fill")
                                        .font(.caption2.weight(.semibold)).padding(5).foregroundStyle(.white)
                                        .background(.black.opacity(0.68), in: Capsule()).padding(5)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(asset.kind == .movie ? "播放视频，\(asset.length)" : "打开照片")
                    .accessibilityIdentifier(asset.kind == .movie ? "savedMovie" : "savedPhoto")
                    .overlay(alignment: .topTrailing) {
                        if let removing {
                            Button { removing(asset) } label: {
                                Image(systemName: "xmark.circle.fill").font(.title3)
                                    .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.65))
                                    .frame(width: 36, height: 36)
                            }.buttonStyle(.borderless).accessibilityLabel("移除附件")
                        }
                    }
                }
            }
        }
        .scrollIndicators(.hidden)
        .fullScreenCover(item: $viewing) { asset in
            TripPlayer(asset: asset, url: asset.url(in: folder(asset)))
        }
    }
}

private struct TripPlayer: View {
    let asset: TripAsset
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var photo: CGImage?
    @State private var player: AVPlayer?
    @State private var failed = false
    @State private var zoom = 1.0
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if failed {
                ContentUnavailableView("附件暂时无法打开", systemImage: "exclamationmark.triangle",
                                       description: Text("请检查文件是否可用。原记录仍然保留。"))
            } else if let photo {
                Image(decorative: photo, scale: 1).resizable().scaledToFit()
                    .accessibilityElement().accessibilityLabel("收藏照片").accessibilityIdentifier("travelPhoto")
                    .scaleEffect(zoom)
                    .gesture(MagnifyGesture().onChanged { zoom = min(4, max(1, $0.magnification)) }
                        .onEnded { _ in withAnimation { zoom = 1 } })
            } else if let player { VideoPlayer(player: player).accessibilityIdentifier("travelPlayer") }
            else { ProgressView() }
        }
        .safeAreaInset(edge: .top) {
            HStack {
                Text(asset.kind == .photo ? "照片" : "视频").font(.headline)
                Spacer()
                Button("完成") { player?.pause(); dismiss() }.accessibilityIdentifier("closeTripMedia")
            }.padding(.horizontal).frame(height: 46)
        }
        .preferredColorScheme(.dark)
        .task {
            guard FileManager.default.isReadableFile(atPath: url.path) else { failed = true; return }
            if asset.kind == .movie {
                let movie = AVURLAsset(url: url)
                guard (try? await movie.load(.isPlayable)) == true, !Task.isCancelled else { failed = true; return }
                let p = AVPlayer(playerItem: AVPlayerItem(asset: movie))
                player = p
                p.play()
            } else {
                let file = url
                let image = await Task.detached { TripImages.read(file, pixels: 3_072) }.value
                if !Task.isCancelled { photo = image; failed = image == nil }
            }
        }
        .onDisappear { player?.pause(); player = nil }
    }
}
