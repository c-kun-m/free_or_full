import SwiftUI

// Test-only entry point, copied into an isolated app on a fresh simulator.
@main
struct LocalProbeApp: App {
    private struct Fixture: Decodable {
        let address, fingerprint, code: String
    }
    @StateObject private var model = AssistantModel(
        cacheURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
        saveCredentials: { _ in })
    @State private var ready = false
    @State private var failedAt: String?
    var body: some Scene {
        WindowGroup {
            if ready {
                ContentView().environmentObject(model).environmentObject(FootprintHub.shared)
            } else if let failedAt {
                Text("Fixture failed at " + failedAt).accessibilityIdentifier("fixtureFailed")
            } else {
                ProgressView().task { await prepare() }
            }
        }
    }

    private func prepare() async {
        var stage = "configuration"
        do {
            guard Bundle.main.bundleIdentifier?.hasPrefix("com.phoneassistant.localprobe.") == true,
                  let file = Bundle.main.url(forResource: "LocalFeatures", withExtension: "json") else {
                throw BookError.invalid
            }
            let cloud = ProcessInfo.processInfo.environment["PA_PROBE_CONSENT"] == "1"
            let fixtures = try JSONDecoder().decode([String: Fixture].self, from: Data(contentsOf: file))
            guard let fixture = fixtures[cloud ? "cloud" : "local"] else { throw BookError.invalid }
            stage = "pairing"
            guard fixture.address.hasPrefix("https://127.0.0.1:"),
                  let port = UInt16(fixture.address.dropFirst("https://127.0.0.1:".count)), port > 0,
                  await model.pair(address: fixture.address, fingerprint: fixture.fingerprint, code: fixture.code)
            else { throw BookError.invalid }
            stage = "connection"
            for _ in 0..<200 where !model.isConnected { try await Task.sleep(for: .milliseconds(30)) }
            guard model.isConnected else { throw BookError.invalid }
            stage = "capabilities"
            if cloud {
                guard model.chatModel == nil, model.recommendedModel == AssistantModel.flash,
                      model.visionModels == [AssistantModel.flash], model.embeddingModel == nil else { throw BookError.invalid }
                model.draft = "合成图片，取消上传"
                ready = true
                return
            }
            model.chooseChatModel("ollama/pa-eye:1")
            guard model.visionTarget != nil, model.hybridTarget != nil, let api = model.api else { throw BookError.invalid }
            stage = "memories"
            for item in ["最早去南门", "备用去西门", "有红茶", "可以散步", "可以停车", "午后休息"] {
                _ = try await api.post("v2/memories", body: ["text": "茶园 " + item], as: MemoryEntry.self)
            }
            model.draft = "合成图片描述"
            ready = true
        } catch { failedAt = stage }
    }
}
