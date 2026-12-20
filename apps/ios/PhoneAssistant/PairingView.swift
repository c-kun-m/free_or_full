import SwiftUI

struct DesktopPairing {
    let address, fingerprint, code: String

    // Import the three lines printed by the companion. No clipboard reads
    // until a PasteButton gesture. No connection until a separate tap.
    init?(_ block: String) {
        guard block.utf8.count <= 4096 else { return nil }
        let lines = block.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        func single(_ label: String) -> String? {
            let matches = lines.filter { $0.hasPrefix(label) }
            guard matches.count == 1, let line = matches.first else { return nil }
            return line.dropFirst(label.count).trimmingCharacters(in: .whitespaces)
        }
        func hex(_ input: String, length: Int) -> Bool {
            input.utf8.count == length && input.allSatisfy { $0.isASCII && $0.isHexDigit }
        }
        guard let code = single("Pairing code (one use, 5 minutes):"), hex(code, length: 32),
              let fingerprint = single("TLS certificate SHA-256:"), hex(fingerprint, length: 64),
              let address = single("Address:"), address.utf8.count <= 256,
              let url = URLComponents(string: address), url.scheme == "https",
              let host = url.host, !host.isEmpty, let port = url.port, (1...65535).contains(port),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty, url.url?.absoluteString == address else { return nil }
        self.address = address
        self.fingerprint = fingerprint.lowercased()
        self.code = code.lowercased()
    }
}

private enum Unpair: String, Identifiable {
    case forget, revoke
    var id: String { rawValue }
    var label: String { self == .revoke ? "撤销并移除配对" : "仅移除本机配对" }
    var detail: String {
        let impact = self == .revoke ?
            "会请求电脑停止此配对的对话与后台任务，撤销旧凭证。已发出的请求仍可能产生用量。" :
            "电脑上的凭证和后台任务仍可能有效。请在电脑端另行撤销。"
        return impact + "本机聊天缓存、离线记忆、未发送的草稿和待核对请求将被清除。保留手机账本、行程和电脑上的数据。重新配对将进入新空间。"
    }
}

struct PairingView: View {
    @EnvironmentObject private var model: AssistantModel
    @Environment(\.dismiss) private var dismiss
    @State private var address = "https://"
    @State private var fingerprint = ""
    @State private var code = ""
    @State private var failure: String?
    @State private var removing: Unpair?
    @State private var confirmSwitch = false

    var body: some View {
        NavigationStack {
            Form {
                if model.isPaired { current }
                Section("电脑连接信息") {
                    HStack {
                        PasteButton(payloadType: String.self) { strings in
                            guard strings.count == 1, let info = strings.first.flatMap(DesktopPairing.init) else {
                                failure = "请一次复制电脑显示的配对码、TLS 指纹和地址三行原文。"
                                return
                            }
                            address = info.address
                            fingerprint = info.fingerprint
                            code = info.code
                            failure = nil
                        }
                        .accessibilityIdentifier("pastePairing")
                        Text("粘贴电脑显示的三行信息").font(.caption).foregroundStyle(.secondary)
                    }
                    if address.hasPrefix("https://127.") || address.hasPrefix("https://0.0.0.0:") || address.hasPrefix("https://[::]:") {
                        Text("手机需要填入能访问的电脑地址。127.0.0.1 仅适用于同一台 Mac 的模拟器。").font(.caption).foregroundStyle(.orange)
                    }
                    TextField("HTTPS 地址", text: $address)
                        .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("pairingAddress")
                    TextField("证书 SHA-256 指纹", text: $fingerprint, axis: .vertical)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("pairingFingerprint")
                    SecureField("一次性配对码", text: $code)
                        .textContentType(.oneTimeCode)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .accessibilityIdentifier("oneTimePairingCode")
                    Text("核对电脑终端显示的地址和完整指纹后再连接。配对码 5 分钟内有效，仅用一次，请勿转发。")
                        .font(.caption).foregroundStyle(.secondary)
                }.disabled(model.isPairing)
                if let failure { Section { Text(failure).foregroundStyle(.red).textSelection(.enabled) } }
                Button {
                    if model.isPaired { confirmSwitch = true }
                    else { connect() }
                } label: {
                    if model.isPairing { ProgressView("正在配对…") } else { Text("连接电脑") }
                }
                .disabled(model.isPairing || model.sending || code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || fingerprint.isEmpty)
                .accessibilityIdentifier("pairComputer")
            }
            .navigationTitle("配对电脑")
            .toolbar { Button("关闭") { dismiss() }.disabled(model.isPairing) }
            .interactiveDismissDisabled(model.isPairing)
            .alert(item: $removing) { action in
                Alert(title: Text(action.label + "？"), message: Text(action.detail), primaryButton: .destructive(Text(action.label)) {
                    Task {
                        do { try await model.unpair(revoke: action == .revoke); dismiss() }
                        catch { failure = error.localizedDescription }
                    }
                }, secondaryButton: .cancel(Text("取消")))
            }
            .alert("确定切换配对？", isPresented: $confirmSwitch) {
                Button("切换配对") { connect() }
                Button("取消", role: .cancel) {}
            } message: {
                Text("切换成功后会清除旧聊天缓存、离线记忆和未发送的草稿，暂停旧账本同步。手机账本与行程保留。旧电脑仍可能产生后台用量，如需停用请先撤销。")
            }
        }
    }
    private var current: some View {
        Section("当前配对") {
            Text(model.connection)
            if let id = model.deviceID {
                Text(id).font(.caption.monospaced()).textSelection(.enabled)
            }
            if model.supportsRevocation {
                Button(Unpair.revoke.label, role: .destructive) { removing = .revoke }
                    .disabled(!model.isConnected)
                    .accessibilityIdentifier("revokeDevice")
            }
            Button(Unpair.forget.label, role: .destructive) { removing = .forget }
                .accessibilityIdentifier("forgetDevice")
        }
        .disabled(model.isPairing || model.sending)
    }

    private func connect() {
        failure = nil
        // The code can be used exactly once. Clear the secure field before
        // it leaves the screen so it isn't offered as a reusable password.
        let submitted = code
        code = ""
        Task {
            if await model.pair(address: address, fingerprint: fingerprint, code: submitted) { dismiss() }
            else {
                code = submitted
                failure = model.error
                model.error = nil
            }
        }
    }
}
