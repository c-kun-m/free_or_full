import SwiftUI

#if targetEnvironment(simulator)
// Replaces only the entry point of the test bundle on a disposable simulator.
// The real screens decide whether to offer, open or dismiss each result.
@main
struct ResearchProbeApp: App {
    private struct Fixture: Decodable {
        let address, fingerprint, code: String
    }
    @StateObject private var model = AssistantModel(
        cacheURL: URL.temporaryDirectory.appending(path: UUID().uuidString),
        saveCredentials: { _ in })
    @StateObject private var hub = FootprintHub.shared
    @State private var ready = false
    @State private var stage = "连接离线演示服务"
    @State private var failed = false
    @State private var result: StewardGoal?
    @State private var seeded = false
    @State private var submitted = false
    @State private var withdrawn = false

    var body: some Scene {
        WindowGroup {
            if failed {
                Text("模拟失败 · " + stage).accessibilityIdentifier("fixtureFailed")
            } else if !ready {
                ProgressView(stage).task { await prepare() }
            } else {
                ContentView().environmentObject(model).environmentObject(hub)
                    .task(id: hub.prefs.researchAdvice) {
                        guard hub.prefs.researchAdvice, !submitted else { return }
                        submitted = true
                        #if RESULT_WHILE_OPEN
                        #if RESULT_AFTER_AGENDA
                        // Seed a real list-only agenda item. The quiet window ends
                        // on a minute boundary, 50–110 s after this save.
                        do {
                            let item = AgendaItem(title: "模拟会议", date: Date().addingTimeInterval(110 - 15 * 60),
                                                  channel: .list)
                            _ = try await DayBook.shared.save([item])
                        } catch { failed = true; return }
                        #endif
                        // The UI test switches back to chat, waits for the empty
                        // feed and triggers completion without opening another tab.
                        seeded = true
                        #else
                        stage = "生成授权后的研究成果"
                        do {
                            result = try await complete("周末郊游带什么", priority: 1)
                            seeded = true
                        } catch { failed = true }
                        #endif
                    }
                    .overlay {
                        if seeded {
                            Button("测试数据已就绪") {
                                seeded = false
                                #if RESULT_WHILE_OPEN
                                let initial = model.researchRevision
                                stage = "接收已订阅的结果变化"
                                Task {
                                    do {
                                        guard initial > 0 else { throw BookError.invalid }
                                        result = try await complete("周末郊游带什么", priority: 1)
                                        for _ in 0..<100 where initial == model.researchRevision {
                                            try await Task.sleep(for: .milliseconds(40))
                                        }
                                        guard model.researchRevision > initial else { throw BookError.invalid }
                                    } catch { failed = true }
                                }
                                #endif
                            }.accessibilityIdentifier("fixtureReady").buttonStyle(.borderedProminent)
                        }
                        #if WITHDRAW_RESULT
                        if !seeded, let result, !withdrawn {
                            Button("模拟电脑撤回此结果") {
                                Task {
                                    stage = "撤回研究成果"
                                    do {
                                        guard let api = model.api else { throw BookError.invalid }
                                        try await GoalService(api: api).delete(result)
                                        withdrawn = true
                                    } catch { failed = true }
                                }
                            }.accessibilityIdentifier("fixtureWithdraw").buttonStyle(.borderedProminent)
                        }
                        #endif
                    }
            }
        }
    }

    private func prepare() async {
        do {
            guard Bundle.main.bundleIdentifier?.hasPrefix("com.phoneassistant.researchprobe.") == true,
                  let file = Bundle.main.url(forResource: "SyntheticResearch", withExtension: "json") else {
                throw BookError.invalid
            }
            let data = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: file))
            let prefix = "https://127.0.0.1:"
            guard data.address.hasPrefix(prefix), let port = UInt16(data.address.dropFirst(prefix.count)), port > 0,
                  await model.pair(address: data.address, fingerprint: data.fingerprint, code: data.code) else {
                throw BookError.invalid
            }
            for _ in 0..<200 where !model.isConnected { try await Task.sleep(for: .milliseconds(30)) }
            guard model.isConnected, model.isDemo, model.supportsResearchNotices, let api = model.api,
                  model.bookBinding != nil, !hub.prefs.researchAdvice else { throw BookError.invalid }
            await model.restore()
            hub.resume()
            stage = "配置演示预算"
            let settings = AnalysisSettings(api: api, demo: true)
            await settings.load()
            settings.select("standard")
            settings.draft?.paused = false
            settings.draft?.enabled = true
            await settings.save()
            guard settings.issue == nil else { throw BookError.invalid }
            stage = "在授权前生成历史成果"
            _ = try await complete("历史任务整理说明", priority: 2)
            ready = true
        } catch { failed = true }
    }

    private func complete(_ title: String, priority: Int) async throws -> StewardGoal {
        guard let api = model.api, model.isDemo else { throw BookError.invalid }
        let service = GoalService(api: api)
        let policy = try await service.policy()
        var input = GoalInput()
        input.priority = priority
        input.title = title
        let plan = try await service.save(input, editing: nil)
        var goal = try await service.perform("run", goal: plan, policy: policy)
        for _ in 0..<120 where goal.state == "running" {
            try await Task.sleep(for: .milliseconds(50))
            goal = try await service.detail(goal.id)
        }
        guard goal.state == "done", goal.steps.last?.result?.isEmpty == false else { throw BookError.invalid }
        return goal
    }
}
#endif
