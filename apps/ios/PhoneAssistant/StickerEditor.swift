import SwiftUI
import PhotosUI

struct StickerEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var design: StickerDesign
    @State private var photo: CGImage?
    @State private var selection: PhotosPickerItem?
    @State private var loading = false
    @State private var file: StickerFile?
    @State private var issue: String?
    @FocusState private var editing: Bool

    init(prompt: StickerPrompt) {
        _design = State(initialValue: StickerDesign(text: prompt.text))
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    StickerPreview(design: $design, photo: photo)
                        .aspectRatio(1, contentMode: .fit).frame(maxWidth: 320)
                        .frame(maxWidth: .infinity)
                        .accessibilityIdentifier("stickerCanvas")
                    if let issue { Text(issue).font(.subheadline).foregroundStyle(.red) }
                    source
                    Divider()
                    caption
                    Divider()
                    backgroundOptions
                    Picker("导出大小", selection: $design.pixels) {
                        Text("512 × 512").tag(512)
                        Text("1024 × 1024").tag(1024)
                    }.pickerStyle(.segmented)
                    Text("图片和文字只在手机上处理。生成 PNG 后可以通过系统分享菜单保存或发送。关闭编辑页后不保留原图。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .frame(maxWidth: 530)
                .padding(.horizontal, 20).padding(.vertical, 16)
            }
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .bottom) { exportBar }
            .navigationTitle("做表情包")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }.accessibilityIdentifier("closeStudio")
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成") { editing = false }
                }
            }
        }
        .onChange(of: design) { _, _ in file = nil }
        .task(id: selection) {
            guard let item = selection else { return }
            loading = true
            issue = nil
            file = nil
            defer { loading = false; selection = nil }
            do {
                let chosen = try await ChosenPhoto.read(item)
                let image = try await PicturePipeline.shared.image(from: chosen)
                guard !Task.isCancelled else { return }
                design.recenter()
                photo = image
            } catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
    }

    private var source: some View {
        VStack(spacing: 12) {
            HStack {
                PhotosPicker(selection: $selection, matching: .images, preferredItemEncoding: .current) {
                    Label("从照片选择", systemImage: "photo")
                }.disabled(loading).accessibilityIdentifier("choosePhoto")
                if loading { ProgressView() }
                Spacer()
                if photo != nil {
                    Button("改用模板") { photo = nil; file = nil; design.recenter() }.disabled(loading)
                } else {
                    Text("或选择表情").foregroundStyle(.secondary).font(.subheadline)
                }
            }
            if let photo {
                Picker("照片布局", selection: $design.fill) {
                    Text("铺满").tag(true)
                    Text("完整显示").tag(false)
                }.pickerStyle(.segmented)
                    .onChange(of: design.fill) { _, _ in design.recenter() }
                HStack {
                    Image(systemName: "minus.magnifyingglass")
                    Slider(value: $design.zoom, in: 1...4)
                        .accessibilityLabel("缩放照片")
                        .onChange(of: design.zoom) { _, _ in
                            design.move(by: .zero, source: CGSize(width: photo.width, height: photo.height))
                        }
                    Button("复位") { design.recenter() }
                }
                Text("可以在画布上拖动和双指缩放照片。").font(.caption).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    ForEach(StickerMood.allCases) { mood in
                        Button { design.choose(mood) } label: {
                            VStack(spacing: 2) {
                                DumplingDrawing(mood: mood).frame(width: 52, height: 52)
                                Text(mood.rawValue).font(.caption)
                            }.padding(.vertical, 6).frame(maxWidth: .infinity)
                                .background(design.mood == mood ? Color.accentColor.opacity(0.14) :
                                    Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 13))
                        }.buttonStyle(.plain)
                            .accessibilityLabel(mood.rawValue).accessibilityIdentifier("mood-" + mood.rawValue)
                            .accessibilityAddTraits(design.mood == mood ? .isSelected : [])
                    }
                }
            }
        }
    }

    private var caption: some View {
        VStack(spacing: 12) {
            if design.edge != .none {
                HStack {
                    TextField("输入配字", text: $design.caption, axis: .vertical)
                        .textFieldStyle(.roundedBorder).focused($editing).lineLimit(1...2)
                        .accessibilityIdentifier("captionInput")
                        .onChange(of: design.caption) { _, value in
                            let clean = String(value.replacingOccurrences(of: "\n", with: " ").prefix(24))
                            if clean != value { design.caption = clean }
                        }
                    Text("\(design.caption.count)/24").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Picker("配字位置", selection: $design.edge) {
                ForEach(CaptionEdge.allCases) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            if design.edge != .none {
                HStack {
                    Text("字").font(.footnote)
                    Slider(value: $design.size, in: 22...54).accessibilityLabel("配字大小")
                    Text("字").font(.title2.bold())
                }.foregroundStyle(.secondary)
            }
        }
    }

    private var backgroundOptions: some View {
        HStack {
            Text("背景").font(.subheadline.bold())
            Spacer()
            ForEach(StickerPaper.allCases) { paper in
                Button { design.paper = paper } label: {
                    Circle().fill(paper.paint).frame(width: 35, height: 35)
                        .overlay {
                            if paper == .clear {
                                Image(systemName: "circle.slash").font(.title2)
                            } else if design.paper == paper {
                                Image(systemName: "checkmark").bold().foregroundStyle(.black)
                            }
                        }
                        .padding(4)
                        .overlay(Circle().stroke(design.paper == paper ? Color.accentColor : Color.clear, lineWidth: 2))
                }.accessibilityLabel(paper.rawValue).accessibilityAddTraits(design.paper == paper ? .isSelected : [])
            }
        }
    }

    private var exportBar: some View {
        HStack(spacing: 12) {
            if let file, let image = UIImage(data: file.png) {
                VStack(alignment: .leading) {
                    Text("PNG 已生成").font(.subheadline.bold()).accessibilityIdentifier("stickerReady")
                    Text("\(design.pixels) px · \(ByteCountFormatter.string(fromByteCount: Int64(file.png.count), countStyle: .file))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                ShareLink(item: file, preview: SharePreview("表情包", image: Image(uiImage: image))) {
                    Label("保存或分享", systemImage: "square.and.arrow.up")
                }
                .accessibilityIdentifier("shareSticker")
            } else {
                Button {
                    editing = false
                    do { file = try design.render(photo); issue = nil }
                    catch { issue = error.localizedDescription }
                } label: { Label("生成 PNG", systemImage: "wand.and.stars").frame(maxWidth: .infinity) }
                    .accessibilityIdentifier("renderSticker")
                    .disabled(loading)
            }
        }.buttonStyle(.borderedProminent).controlSize(.large).padding(.horizontal, 20).padding(.vertical, 10)
            .background(.bar)
    }
}

private struct StickerPreview: View {
    @Binding var design: StickerDesign
    let photo: CGImage?
    @GestureState private var drag: CGSize = .zero
    @GestureState private var pinch: CGFloat = 1

    var body: some View {
        GeometryReader { geometry in
            let scale = max(0.001, geometry.size.width / StickerDesign.side)
            let art = StickerArtwork(design: design, photo: photo, drag: drag, pinch: pinch)
                .scaleEffect(scale, anchor: .topLeading)
                .frame(width: geometry.size.width, height: geometry.size.width, alignment: .topLeading)
                .background(Color(uiColor: .secondarySystemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .contentShape(Rectangle())
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("表情包预览")
            if let photo {
                let source = CGSize(width: photo.width, height: photo.height)
                art.gesture(DragGesture(minimumDistance: 3)
                    .updating($drag) { value, state, _ in
                        state = CGSize(width: value.translation.width / scale, height: value.translation.height / scale)
                    }
                    .onEnded { value in
                        let offset = CGSize(width: value.translation.width / scale, height: value.translation.height / scale)
                        design.move(by: offset, source: source)
                    })
                    .simultaneousGesture(MagnifyGesture().updating($pinch) { value, state, _ in
                        state = value.magnification
                    }.onEnded { value in
                        design.zoom = max(1, min(4, design.zoom * value.magnification))
                        design.move(by: .zero, source: source)
                    })
            } else { art }
        }
    }
}
