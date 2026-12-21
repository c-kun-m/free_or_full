import SwiftUI
import PhotosUI
import ImageIO
import UniformTypeIdentifiers

extension PicturePipeline {
    func prepareQuestion(_ photo: ChosenPhoto) throws -> Data {
        let thumbnail = try image(from: photo)
        try Task.checkCancellation()
        // Flatten transparencies on white and remove the original color profile,
        // location and camera metadata by writing a new sRGB raster.
        let width = thumbnail.width, height = thumbnail.height
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw PhotoProblem.unsupported }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        canvas.setFillColor(gray: 1, alpha: 1)
        canvas.fill(bounds)
        canvas.draw(thumbnail, in: bounds)
        guard let raster = canvas.makeImage() else { throw PhotoProblem.unsupported }
        for quality in [0.88, 0.73, 0.55, 0.37] {
            try Task.checkCancellation()
            let bytes = NSMutableData()
            guard let encoder = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil)
            else { throw PhotoProblem.unsupported }
            CGImageDestinationAddImage(encoder, raster, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(encoder) else { throw PhotoProblem.unsupported }
            if bytes.length <= ImageChatUpload.maxBytes { return bytes as Data }
        }
        throw ReceiptProblem.tooLarge
    }
}

struct PhotoDestination: Identifiable {
    let id = UUID()
    let modelID: String
    let generation: Int
    let draft: String
}

struct ImageQuestion: View {
    @EnvironmentObject private var model: AssistantModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    let target: PhotoDestination
    let narrate: Bool
    @State private var question: String
    @State private var selection: PhotosPickerItem?
    @State private var image: Data?
    @State private var preparing = false
    @State private var problem: String?
    @State private var submitted = false
    @State private var checkingChart = false
    @State private var confirmCloud = false
    private var cloud: Bool { target.modelID == AssistantModel.flash }

    init(target: PhotoDestination, narrate: Bool) {
        self.target = target
        self.narrate = narrate
        _question = State(initialValue: target.draft)
    }

    private var sameDestination: Bool {
        model.connectionGeneration == target.generation && model.visionTarget == target.modelID &&
        model.pending == nil && !model.sending && model.draft == target.draft
    }
    private var canSend: Bool {
        sameDestination && !submitted && !preparing && !checkingChart && image != nil && scene == .active &&
        !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && question.unicodeScalars.count <= 2000
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Label(target.modelID, systemImage: cloud ? "cloud" : "desktopcomputer")
                    Text(cloud
                         ? "确认后，电脑会把预览图和问题发给 DeepSeek。可能产生 API 费用。请先检查图中是否有隐私信息。"
                         : "点发送后，配对电脑会收到压缩图和本次问题。聊天只保存文字，可能包含图中隐私。模型可能猜错金额。")
                        .font(.footnote)
                    if !sameDestination { Text("连接、模型或草稿有变化，请返回聊天重新选择。").foregroundStyle(.red) }
                } header: { Text(cloud ? "DeepSeek 云端 · 新对话" : "电脑本地模型 · 新对话") }
                Section {
                    if let image, let preview = UIImage(data: image) {
                        Image(uiImage: preview).resizable().scaledToFit().frame(maxHeight: 254)
                            .frame(maxWidth: .infinity).accessibilityLabel("准备发送的图片")
                    }
                    if preparing { ProgressView("正在本机处理图片…") }
                    if image != nil {
                        Button {
                            checkingChart = true
                        } label: {
                            Label("本机核对柱状图金额", systemImage: "chart.bar")
                        }.accessibilityIdentifier("checkChart")
                    }
                    let hasPhoto = image != nil
                    PhotosPicker(selection: $selection, matching: .images) {
                        Label(hasPhoto ? "更换图片" : "从照片中选择一张", systemImage: "photo")
                    }.disabled(preparing).accessibilityIdentifier("chooseQuestionImage")
                    if let problem { Text(problem).foregroundStyle(.red) }
                } header: { Text("只发送预览里的图片") }
                Section {
                    TextField("想了解这张图的什么内容？", text: $question, axis: .vertical)
                        .lineLimit(2...6).accessibilityIdentifier("imageQuestionText")
                    if question.unicodeScalars.count > 2000 { Text("问题最多 2000 个字符。").foregroundStyle(.red) }
                } header: { Text("你的问题") }
                Text(cloud
                     ? "不附带历史或记忆。小管家只保存问答文字，文字可能包含图中内容。云端服务按其规则处理图片。金额请自行核对。"
                     : "提问不附带历史或记忆。小管家不保存图片，也不把本次问答用于记忆整理。电脑的模型服务可能缓存输入，请使用可信的离线服务。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            .navigationTitle("看图提问")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(cloud ? "发给云端" : "发送") {
                        if cloud { confirmCloud = true } else { send() }
                    }
                        .disabled(!canSend)
                        .accessibilityLabel("发送图片和问题")
                        .accessibilityIdentifier("sendImageQuestion")
                }
            }
        }
        .alert("发送这张图给 DeepSeek？", isPresented: $confirmCloud) {
            Button("仅发送这一次") { send(cloudConsent: true) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("电脑会把这张压缩图和当前问题交给 DeepSeek Flash。可能产生 API 费用，取消后不会上传。")
        }
        .sheet(isPresented: $checkingChart) {
            if let image { ChartReview(jpeg: image) }
        }
        .onChange(of: scene) { _, value in
            if value == .background { checkingChart = false; selection = nil; image = nil; dismiss() }
        }
        .onChange(of: selection) { _, _ in image = nil }
        .task(id: selection) {
            guard let picked = selection else { return }
            preparing = true
            image = nil
            problem = nil
            defer { if selection == picked { preparing = false } }
            do {
                let photo = try await ChosenPhoto.read(picked)
                let jpeg = try await PicturePipeline.shared.prepareQuestion(photo)
                guard !Task.isCancelled, selection == picked else { return }
                image = jpeg
            } catch {
                guard !Task.isCancelled, selection == picked else { return }
                problem = "没能处理这张照片。请换一张 20 MB 以内的静态图片。"
                selection = nil
                preparing = false
            }
        }
    }

    private func send(cloudConsent: Bool = false) {
        guard cloudConsent == cloud, canSend, let jpeg = image else { return }
        submitted = true
        let text = question
        image = nil
        dismiss()
        Task {
            await model.sendPhoto(jpeg, question: text, modelID: target.modelID,
                                  generation: target.generation, narrate: narrate, cloudConsent: cloudConsent)
        }
    }
}
