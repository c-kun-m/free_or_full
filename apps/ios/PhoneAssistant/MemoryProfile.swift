import SwiftUI

struct MemoryProfile: Codable, Equatable, Sendable {
    var kind = "fact"
    var importance = 1
    var certainty = "explicit"
    var tags: [String] = []
    var pinned = false
    var `private` = false
    var expires_ms: Int64 = 0
    var topic: String?
    var value: String?

    var valid: Bool {
        (0...3).contains(importance) && tags.count <= 8 && tags.allSatisfy { !$0.isEmpty && $0.unicodeScalars.count <= 24 } &&
        (topic ?? "").unicodeScalars.count <= 48 && (value ?? "").unicodeScalars.count <= 96 &&
        ((topic ?? "").trimmingCharacters(in: .whitespaces).isEmpty == (value ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
    }
    var expiry: Date? {
        expires_ms > 0 ? Date(timeIntervalSince1970: Double(expires_ms) / 1000) : nil
    }
    var kindLabel: String {
        ["fact":"事实", "preference":"偏好", "event":"事件", "person":"人物", "project":"项目", "idea":"想法"][kind] ?? kind
    }
}

extension MemoryEntry {
    var expired: Bool { if let date = profile?.expiry { return date <= Date() }; return false }
    var available: Bool {
        confirmed && archived != true && contested != true && profile?.certainty != "tentative" && !expired
    }
    var offlineAllowed: Bool { available && profile?.private != true }
    var badges: [String] {
        var labels: [String] = []
        if let profile {
            if profile.pinned { labels.append("置顶") }
            labels.append(profile.kindLabel)
            if profile.private { labels.append("仅本地模型") }
            if profile.certainty == "tentative" { labels.append("待核实") }
            if profile.certainty == "likely" { labels.append("大致确定") }
        }
        if locked == true { labels.append("已锁定") }
        if archived == true { labels.append("已归档") }
        else if expired { labels.append("已过期") }
        else if contested == true { labels.append("有冲突") }
        if duplicate == true { labels.append("可能重复") }
        return labels
    }
}

struct MemoryProfileFields: View {
    @Binding var profile: MemoryProfile
    let localOnly: Bool
    @State private var tags: String
    init(profile: Binding<MemoryProfile>, localOnly: Bool) {
        _profile = profile
        self.localOnly = localOnly
        _tags = State(initialValue: profile.wrappedValue.tags.joined(separator: "，"))
    }

    var body: some View {
        Section("记忆设置") {
            Picker("类型", selection: $profile.kind) {
                ForEach(["fact","preference","event","person","project","idea"], id: \.self) { key in
                    Text(MemoryProfile(kind: key).kindLabel).tag(key)
                }
            }
            Picker("重要程度", selection: $profile.importance) {
                Text("低").tag(0)
                Text("普通").tag(1)
                Text("重要").tag(2)
                Text("很重要").tag(3)
            }
            Picker("可信程度", selection: $profile.certainty) {
                Text("明确").tag("explicit")
                Text("大致确定").tag("likely")
                Text("待核实，暂停召回").tag("tentative")
            }
            TextField("标签，用逗号分隔", text: $tags)
                .onChange(of: tags) { _, value in
                    profile.tags = value.components(separatedBy: CharacterSet(charactersIn: ",，、\n"))
                        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                }
            Text("也可以把常用说法写成标签。比如给「累了会喝红茶」加上「解乏」，精简检索时就能用「解乏」找它。")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("相关度相同时优先使用", isOn: $profile.pinned)
            if !localOnly { Toggle("只给电脑本地模型，不保留离线副本", isOn: $profile.private) }
            Toggle("设置有效期", isOn: Binding(get: { profile.expires_ms > 0 }, set: { on in
                profile.expires_ms = on ? Int64(Date().addingTimeInterval(30 * 86400).timeIntervalSince1970 * 1000) : 0
            }))
            if let expires = profile.expiry {
                DatePicker("到期", selection: Binding(get: { expires }, set: {
                    profile.expires_ms = Int64($0.timeIntervalSince1970 * 1000)
                }), displayedComponents: [.date, .hourAndMinute])
                Text("到期后不再用于回答，可在归档中恢复或删除。").font(.caption).foregroundStyle(.secondary)
            }
        }
        Section {
            TextField("主题，例如常住城市", text: Binding(get: { profile.topic ?? "" }, set: { profile.topic = $0 }))
            TextField("当前值，例如杭州", text: Binding(get: { profile.value ?? "" }, set: { profile.value = $0 }))
            if !profile.valid {
                Text("主题和当前值需成对填写，最长分别为 48 和 96 字。最多 8 个标签，每个 24 字。").foregroundStyle(.red)
            }
        } header: { Text("唯一事实 · 可选") } footer: {
            Text("同一主题出现不同的值时，先停止引用，等你核对。未填写时只识别简单的喜欢和不喜欢。")
        }
    }
}

struct MemorySearch: Encodable, Sendable {
    let q: String
    let filter: String
    let offset: Int
}

private struct MemoryRelation: Decodable, Identifiable, Sendable {
    let reason: String
    let linked: Bool
    let entry: MemoryEntry
    var id: String { entry.id }
    var label: String {
        ["conflict":"同一主题下的不同说法", "duplicate":"内容重复", "manual":"手动关联", "topic":"同主题", "tag":"共同标签"][reason] ?? "其他记录"
    }
}

private struct MemoryAction: Encodable, Identifiable, Sendable {
    let version: Int
    let action: String
    var other: String?
    var other_version: Int?
    var id: String { action + (other ?? "") }
    var title: String {
        ["lock":"锁定这条记忆","unlock":"解除锁定","archive":"归档并暂停引用","restore":"恢复这条记忆",
         "link":"关联这两条记忆","unlink":"解除关联","choose":"保留当前记忆，把另一条归档"][action] ?? action
    }
}

struct MemoryManagement: View {
    let api: any CompanionTransport
    let entry: MemoryEntry
    let invalidate: () -> Void
    let close: () -> Void
    @State private var related = [MemoryRelation]()
    @State private var pending: MemoryAction?
    @State private var picker = false
    @State private var issue: String?
    @State private var busy = false

    var body: some View {
        Section {
            if !entry.badges.isEmpty { Text(entry.badges.joined(separator: " · ")).font(.footnote).foregroundStyle(.secondary) }
            if let topic = entry.claim_key, let value = entry.claim_value { LabeledContent(topic, value: value) }
            if entry.contested == true { Text("冲突未解决前，相关记忆不会用于回答。请核对原文和时间，再选择保留哪一条。").font(.footnote).foregroundStyle(.orange) }
            if entry.confirmed {
                Button(entry.locked == true ? "解除锁定" : "锁定记忆") { set(entry.locked == true ? "unlock" : "lock") }
                if entry.locked != true {
                    Button(entry.archived == true ? "从归档恢复" : "归档，停止用于回答") { set(entry.archived == true ? "restore" : "archive") }
                    Button("关联另一条记忆") { picker = true }
                }
            }
            if let issue { Text(issue).font(.caption).foregroundStyle(.red) }
        } header: { Text("状态与管理") } footer: {
            if entry.locked == true { Text("直接编辑或删除前需要解锁。主动移除来源仍会一并清理衍生记录。") }
        }
        .disabled(busy)
        .task(id: entry.id) {
            do { related = try await api.get("v2/memories/" + entry.id + "/related", as: [MemoryRelation].self) }
            catch { if !Task.isCancelled { issue = error.localizedDescription } }
        }
        .sheet(isPresented: $picker) {
            NavigationStack {
                MemoryBrowser(api: api, picking: entry.id) { item in
                    picker = false
                    set("link", item)
                }
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { picker = false } } }
            }
        }
        .confirmationDialog(pending?.title ?? "", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }), titleVisibility: .visible, presenting: pending) { cmd in
            Button("确认") { Task { await manage(cmd) } }
            Button("取消", role: .cancel) {}
        } message: { _ in Text("作用于已保存的版本。当前页面未保存的修改会放弃。") }
        if !related.isEmpty {
            Section("关联与核对") {
                ForEach(related) { relation in
                    let peer = relation.entry
                    VStack(alignment: .leading, spacing: 8) {
                        Text(relation.label + " · " + String(peer.updated_at.prefix(10))).font(.caption).foregroundStyle(.secondary)
                        Text(peer.text).textSelection(.enabled)
                        Text(peer.badges.joined(separator: " · ")).font(.caption)
                        if entry.confirmed && entry.locked != true && peer.locked != true {
                            if ["conflict","duplicate"].contains(relation.reason) && peer.archived != true &&
                                entry.archived != true && !entry.expired && entry.profile?.certainty != "tentative" {
                                Button("保留当前记忆，归档上面这条") { set("choose", peer) }
                            }
                            Button(relation.linked ? "解除关联" : "固定关联") {
                                set(relation.linked ? "unlink" : "link", peer)
                            }
                        }
                    }.buttonStyle(.borderless).disabled(busy)
                }
            }
        }
    }

    private func set(_ action: String, _ peer: MemoryEntry? = nil) {
        pending = MemoryAction(version: entry.version, action: action, other: peer?.id, other_version: peer?.version)
    }

    private func manage(_ command: MemoryAction) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            invalidate()
            _ = try await api.post("v2/memories/" + entry.id + "/manage", body: command, as: MemoryEntry.self)
            close()
        } catch { issue = error.localizedDescription }
    }
}

struct MemoryBrowser: View {
    let api: any CompanionTransport
    var picking: String? = nil
    let select: (MemoryEntry) -> Void
    @State private var query = ""
    @State private var filter = "all"
    @State private var rows: [MemoryEntry] = []
    @State private var next = false
    @State private var busy = false
    @State private var error: String?
    @State private var marker = UUID()

    var body: some View {
        List {
            if picking == nil {
                Picker("查看", selection: $filter) {
                    Text("全部记忆").tag("all")
                    Text("已确认且在有效期").tag("active")
                    Text("待确认").tag("pending")
                    Text("待核对与即将到期").tag("review")
                    Text("优先使用").tag("pinned")
                    Text("归档与过期").tag("archive")
                }
            }
            if let error { Text(error).foregroundStyle(.red) }
            ForEach(rows.filter { $0.id != picking }) { entry in
                Button { select(entry) } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(entry.text).lineLimit(4)
                        Text(entry.badges.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                        if let tags = entry.profile?.tags, !tags.isEmpty {
                            Text(tags.map { "#" + $0 }.joined(separator: " ")).font(.caption).foregroundStyle(.tint)
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            if busy { ProgressView() }
            else if next { Button("加载更多") { Task { await fetch(reset: false) } } }
            else if rows.isEmpty && error == nil { Text("没有匹配记录").foregroundStyle(.secondary) }
        }
        .navigationTitle(picking == nil ? "记忆检索" : "选择记忆").navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "全文或完整标签")
        .task(id: filter + "|" + query) {
            do { try await Task.sleep(for: .milliseconds(240)) } catch { return }
            await fetch(reset: true)
        }
        .refreshable { await fetch(reset: true) }
    }

    private func fetch(reset: Bool) async {
        let token = UUID()
        marker = token
        if reset { rows = []; next = false }
        busy = true
        defer { if marker == token { busy = false } }
        let request = MemorySearch(q: query, filter: picking == nil ? filter : "active", offset: rows.count)
        do {
            let page = try await api.post("v2/memories/search", body: request, as: [MemoryEntry].self)
            guard marker == token && !Task.isCancelled else { return }
            var ids = Set(rows.map(\.id))
            let added = page.filter { ids.insert($0.id).inserted }
            rows += added
            next = page.count == 100 && !added.isEmpty
            error = nil
        } catch { if marker == token && !Task.isCancelled { self.error = error.localizedDescription } }
    }
}
