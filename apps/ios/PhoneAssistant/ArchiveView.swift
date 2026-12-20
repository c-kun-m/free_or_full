import SwiftUI
import UniformTypeIdentifiers

private struct EncryptedDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let data: Data
    init(_ data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents, bytes.count <= BookArchive.maxBytes else {
            throw ArchiveProblem.invalid
        }
        data = bytes
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}

struct ArchiveView: View {
    @EnvironmentObject private var day: DayModel
    @EnvironmentObject private var agenda: AgendaModel
    @EnvironmentObject private var model: AssistantModel
    @Environment(\.scenePhase) private var phase
    @State private var file: ArchiveFile?
    @State private var storedKey = false
    @State private var revealed = false
    @State private var export = false
    @State private var selecting = false
    @State private var key = ""
    @State private var preview: ArchivePreview?
    @State private var choice = RestoreChoice()
    @State private var busy = false
    @State private var confirm = false
    @State private var problem: String?
    @State private var notice: String?

    var body: some View {
        Form {
            if let problem { Section { Text(problem).foregroundStyle(.red) } }
            if let notice { Section { Text(notice).foregroundStyle(.secondary) } }
            if busy { ProgressView("正在本机处理…") }
            if preview == nil {
                backup
                if file == nil { chooseFile }
            }
            if let preview { review(preview) }
            Section("范围与限制") {
                Text("只包含支出、事项和行程的当前记录，不含历史版本、聊天、照片、声音、配对或模型密钥。单个备份最多 20,000 条、12 MiB。")
                Text("支付渠道随加密备份保存。含渠道的文件需要小管家 0.8 或更新版本恢复。旧备份的渠道保持未标注。")
                Text("本功能由你选择存储位置。iOS 的整机备份仍由系统设置管理。")
            }.font(.footnote).foregroundStyle(.secondary)
        }
        .navigationTitle("加密备份与恢复")
        .navigationBarTitleDisplayMode(.inline)
        .disabled(busy)
        .navigationBarBackButtonHidden(busy)
        .fileExporter(isPresented: $export, document: file.map { EncryptedDocument($0.bytes) },
                      contentType: .data, defaultFilename: "PhoneAssistant-\(Int(Date().timeIntervalSince1970)).pabook") { result in
            switch result {
            case .success: notice = "文件已导出。确认密钥已另存后，可关闭本次备份。"
            case .failure: problem = "未能写入文件，请重新选择保存位置。"
            }
        }
        .fileImporter(isPresented: $selecting, allowedContentTypes: [.data], allowsMultipleSelection: false) { result in
            guard case .success(let files) = result, let url = files.first else { return }
            let input = key
            work {
                let next = try await day.book.previewArchive(at: url, key: input)
                preview = next
                choice = RestoreChoice(expenses: !next.linked)
                key = ""
            }
        }
        .onChange(of: phase) { _, next in if next != .active { revealed = false } }
        .onChange(of: model.connectionGeneration) { _, _ in preview = nil; confirm = false }
        .alert("恢复所选内容？", isPresented: $confirm, presenting: preview) { p in
            Button("确认恢复") { restore(p) }
            Button("取消", role: .cancel) {}
        } message: { p in
            let mirror = p.linked && choice.expenses && p.expenseCount > 0
            Text("将新增 \(choice.additions(p)) 条。" +
                 (choice.fillChannels ? "另给 \(p.missingChannelCount) 笔已有支出补充支付渠道。" : "") +
                 "不会替换已标注的渠道，恢复的行程和闹钟先保持暂停。" +
                 (mirror ? "新支出会加入当前绑定的电脑同步队列。" : ""))
        }
    }

    private var backup: some View {
        Section {
            if let file {
                LabeledContent("记录数", value: String(file.count))
                LabeledContent("文件大小", value: ByteCountFormatter.string(fromByteCount: Int64(file.bytes.count), countStyle: .file))
                Button(revealed ? "隐藏恢复密钥" : "显示恢复密钥") { revealed.toggle() }
                if revealed && phase == .active {
                    Text(file.key).font(.callout.monospaced()).textSelection(.enabled).privacySensitive()
                }
                Text("请将恢复密钥与文件分开存放。每次生成的密钥不同，关闭此页后无法找回。")
                    .font(.footnote).foregroundStyle(.orange)
                Toggle("已单独保存本次恢复密钥", isOn: $storedKey)
                Button("存储加密文件") { revealed = false; export = true }
                    .disabled(!storedKey)
                Button("关闭本次备份") { self.file = nil; storedKey = false; revealed = false; notice = nil }
            } else {
                Button("生成加密备份", systemImage: "lock.doc") {
                    work {
                        file = try await day.book.archive()
                        storedKey = false
                        revealed = false
                        key = ""
                    }
                }.accessibilityIdentifier("generateBackup")
            }
        } header: { Text("导出") }
    }

    private var chooseFile: some View {
        Section {
            SecureField("粘贴 44 位恢复密钥", text: $key)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("选择文件并预览", systemImage: "doc.badge.plus") { selecting = true }
                .disabled(key.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count != 44)
        } header: { Text("恢复") } footer: {
            Text("先输入密钥，再选择自己保存的 .pabook 文件。预览前不会改动手机数据。")
        }
    }

    private func review(_ p: ArchivePreview) -> some View {
        Section {
            LabeledContent("备份时间", value: p.date.formatted(date: .abbreviated, time: .shortened))
            LabeledContent("已有或删除过，不重复新增", value: String(p.skipped))
            if p.missingChannelCount > 0 {
                Toggle("补充已有 \(p.missingChannelCount) 笔支出的缺失渠道", isOn: $choice.fillChannels)
                    .accessibilityIdentifier("restoreMissingChannels")
                Text("仅补编号和同步内容均相同的支出，不改金额、时间或用途。已有渠道和本机有清除记录的支出会跳过。补充渠道不会上传。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if p.expenseCount > 0 {
                Toggle("支出 · 新增 \(p.expenseCount) 笔", isOn: $choice.expenses)
                if p.channelCount > 0 {
                    Text("其中 \(p.channelCount) 笔含支付渠道。渠道只恢复到手机，不发给配对电脑。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if p.linked && choice.expenses {
                    Toggle("同意将新支出加入当前电脑的同步队列", isOn: $choice.includeMirror)
                    Text("暂停中的同步会等恢复后再传输。若要仅保存在本机，请先解除绑定再预览。")
                        .font(.footnote).foregroundStyle(.orange)
                }
            }
            if p.activityCount > 0 { Toggle("事项 · 新增 \(p.activityCount) 条", isOn: $choice.activities) }
            if p.agendaCount > 0 { Toggle("行程 · 新增 \(p.agendaCount) 项，全部暂停", isOn: $choice.agenda) }
            Button("恢复所选记录") { confirm = true }
                .disabled(choice.count(p) == 0 || (p.linked && choice.expenses && p.expenseCount > 0 && !choice.includeMirror))
            Button("放弃预览") { preview = nil; problem = nil }
        } header: { Text("核对导入内容") }
    }

    private func restore(_ p: ArchivePreview) {
        let options = choice
        work {
            let count = try await day.book.restoreArchive(p, choice: options)
            day.changedAfterRestore()
            preview = nil
            await day.refresh()
            await agenda.refresh()
            let added = options.additions(p)
            notice = "已新增 \(added) 条。" +
                (count > added ? "已在本机补充 \(count - added) 笔支付渠道。" : "") +
                (options.agenda && p.agendaCount > 0 ? "恢复的行程需在「全部行程」逐一开启。" : "")
        }
    }
    private func work(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        notice = nil
        problem = nil
        Task {
            defer { busy = false }
            do { try await action() } catch { problem = error.localizedDescription }
        }
    }
}
