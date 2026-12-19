import XCTest
@testable import PhoneAssistant

private actor SettingsTransport: CompanionTransport {
    var policy = AnalysisPolicy(version: 1, enabled: true, paused: false, daily: 2, weekly: 10, per_run: 1,
        daily_seconds: 60, run_seconds: 20,
        routes: ["memory": .init(limit: 2, model: "ollama/small"), "reflection": .init(limit: 0, model: "ollama/small"),
                 "research": .init(limit: 0, model: "ollama/large")],
        model_limits: ["ollama/small": 2, "ollama/large": 1])
    var submitted: Data?
    private var loseAcceptance = false
    func dropNextResponse() { loseAcceptance = true }
    func invalidate() { policy.version += 1 }

    func get<T: Decodable & Sendable>(_ path: String, as: T.Type) async throws -> T {
        let data: Data
        switch path {
        case "v2/models": data = Data(#"{"demo":false,"models":["ollama/small","ollama/large"]}"#.utf8)
        case "v2/background/policy": data = try JSONEncoder().encode(policy)
        case "v2/background/presets": data = try JSONEncoder().encode(["light": policy])
        case "v2/runs/latest": data = Data(#"{"run":null}"#.utf8)
        case "v2/usage":
            data = Data(#"{"today":1,"week":1,"held_today":0,"unknown_today":0,"used_or_reserved_ms":42,"day_resets":"2026-12-19T00:00:00+08:00","week_resets":"2026-12-21T00:00:00+08:00"}"#.utf8)
        default: throw ClientError.message(path)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    func put<T: Decodable & Sendable, B: Encodable & Sendable>(_ path: String, body: B, as: T.Type) async throws -> T {
        let next = try JSONDecoder().decode(AnalysisPolicy.self, from: JSONEncoder().encode(body))
        guard path == "v2/background/policy", policy.version == next.version else { throw ClientError.http(409, "conflict") }
        policy = next
        policy.version += 1
        return try JSONDecoder().decode(T.self, from: JSONEncoder().encode(policy))
    }

    func post<T: Decodable & Sendable, B: Encodable & Sendable>(_ path: String, body: B, as: T.Type) async throws -> T {
        if path == "v2/runs" {
            submitted = try JSONEncoder().encode(body)
            if loseAcceptance {
                loseAcceptance = false
                throw ClientError.message("timeout")
            }
            return try JSONDecoder().decode(T.self, from: Data(#"{"id":"1","status":"running","category":"memory","model":"ollama/small"}"#.utf8))
        }
        guard path == "v2/background/pause" || path == "v2/background/resume" else { throw ClientError.message(path) }
        policy.paused = path.hasSuffix("/pause")
        policy.version += 1
        return try JSONDecoder().decode(T.self, from: JSONEncoder().encode(policy))
    }
    func events(after: Int, interrupt: Bool) -> URLSessionWebSocketTask { URLSession.shared.webSocketTask(with: URL(string: "wss://localhost")!) }
    func close() {}
}

@MainActor
final class AnalysisSettingsTests: XCTestCase {
    func testToolsBindToHostAndChangingPresetDoesNotGrantNewDestinations() async {
        let transport = SettingsTransport()
        var p = await transport.policy
        let host = HostBudget(daily_fen: 0, monthly_fen: 0, library: false,
                              web_provider: "wikipedia-zh", web_daily: 3, codex_model: "configured", codex_daily: 1)
        p.web_daily = 1
        XCTAssertNotNil(p.budgetProblem(host: host, price: nil))
        p.web_provider = host.web_provider
        p.codex_model = "other-model"
        p.codex_daily = 1
        XCTAssertNotNil(p.budgetProblem(host: host, price: nil))
        p.codex_model = host.codex_model
        XCTAssertNil(p.budgetProblem(host: host, price: nil))
        p.codex_daily = 2
        XCTAssertNotNil(p.budgetProblem(host: host, price: nil))
        p.codex_daily = 1
        var off = p
        off.disableExternalTools()
        off.enabled = false
        XCTAssertNil(p.applying(off).codex_model)
        XCTAssertNil(p.applying(off).web_provider)
        XCTAssertNil(off.applying(p).codex_daily)
        XCTAssertNil(off.applying(p).web_daily)
    }

    func testCloudBudgetRequiresConsentAndNeverUploadsLocalLibrary() async throws {
        let price = FlashPrice(id: "current", model: AnalysisPolicy.flash, currency: "CNY",
            valid_until: "2027-01-18", active: true, reserve_micro: 2105344, input_per_million: 2, output_per_million: 8)
        let host = HostBudget(daily_fen: 500, monthly_fen: 2000, library: true)
        let api = SettingsTransport()
        var p = await api.policy
        p.model_limits[AnalysisPolicy.flash] = 2
        XCTAssertFalse(p.visibleModels.contains(AnalysisPolicy.flash))
        p.routes["memory"]?.model = AnalysisPolicy.flash
        XCTAssertNotNil(p.budgetProblem(host: host, price: price))
        p.price_id = price.id
        p.daily_fen = 210
        p.monthly_fen = 2000
        XCTAssertNotNil(p.budgetProblem(host: host, price: price))
        p.daily_fen = 211
        XCTAssertNil(p.budgetProblem(host: host, price: price))
        p.dream_enabled = true
        p.collect_chats = true
        XCTAssertNotNil(p.budgetProblem(host: host, price: price))
        p.cloud_chats = true
        XCTAssertNil(p.budgetProblem(host: host, price: price))
        p.routes["research"]?.model = AnalysisPolicy.flash
        p.library_daily = 1
        XCTAssertNotNil(p.budgetProblem(host: host, price: price))
        p.disableCloud()
        XCTAssertTrue(p.cloudCategories.isEmpty)
        XCTAssertNil(p.price_id)
        XCTAssertNil(p.cloud_chats)
        XCTAssertEqual(p.routes["memory"]?.limit, 0)
    }

    func testDollarsRequireMatchingModelReceiptAndGrant() async throws {
        let google = "gemini/gemini-3.1-flash-lite"
        let nano = "openai/gpt-5-nano-2025-08-07"
        let sheet = DollarSheet(id: "current", active: true, valid_until: "2027-01-18", prices: [
            .init(model: google, input_cents_per_million: 25, output_cents_per_million: 150, reserve_micro: 360448),
            .init(model: nano, input_cents_per_million: 5, output_cents_per_million: 40, reserve_micro: 20410)
        ])
        let host = HostBudget(daily_fen: 500, monthly_fen: 2000, library: true, daily_cents: 50, monthly_cents: 400)
        let api = SettingsTransport()
        var plan = await api.policy
        plan.model_limits[nano] = 2
        plan.model_limits[google] = 2
        plan.model_limits[AnalysisPolicy.flash] = 2
        XCTAssertFalse(plan.visibleModels.contains(nano))
        plan.routes["memory"]?.model = nano
        func issue() -> String? { plan.budgetProblem(host: host, price: nil, usd: sheet) }
        XCTAssertNotNil(issue())
        plan.usd_price_id = "old"
        plan.daily_cents = 3
        plan.monthly_cents = 40
        XCTAssertNotNil(issue())
        plan.usd_price_id = sheet.id
        XCTAssertTrue(plan.visibleModels.contains(nano))
        XCTAssertFalse(plan.visibleModels.contains(AnalysisPolicy.flash))
        XCTAssertNil(issue())
        plan.dream_enabled = true
        plan.collect_chats = true
        XCTAssertEqual(plan.chatDestination, nano)
        XCTAssertNotNil(issue())
        plan.cloud_chats = true
        XCTAssertNil(issue())
        plan.routes["research"]?.model = google
        plan.daily_cents = 36
        XCTAssertNotNil(issue())
        plan.daily_cents = 37
        XCTAssertNil(issue())
        plan.daily_cents = 51
        XCTAssertNotNil(issue())
        plan.daily_cents = 50
        plan.library_daily = 1
        XCTAssertNotNil(issue())
        plan.library_daily = 0
        XCTAssertNil(issue())
        XCTAssertTrue(plan.confirmation.contains(nano))
        XCTAssertTrue(plan.confirmation.contains(google))
        XCTAssertTrue(plan.confirmation.contains("50 美分"))
        let roundTrip = try JSONDecoder().decode(AnalysisPolicy.self, from: JSONEncoder().encode(plan))
        XCTAssertEqual(roundTrip, plan)
        plan.routes["reflection"]?.model = AnalysisPolicy.flash
        plan.price_id = "cny"
        plan.disableUSD()
        XCTAssertNil(plan.cloud_chats)
        XCTAssertNil(plan.monthly_cents)
        XCTAssertEqual(plan.routes["memory"]?.limit, 0)
        XCTAssertFalse(AnalysisPolicy.isCloud(plan.routes["memory"]?.model))
        XCTAssertEqual(plan.routes["reflection"]?.model, AnalysisPolicy.flash)
        XCTAssertEqual(plan.price_id, "cny")
    }

    func testDraftValidationPauseAndConflict() async throws {
        let api = SettingsTransport()
        let settings = AnalysisSettings(api: api, demo: false)
        await settings.load()
        XCTAssertEqual(settings.usage?.today, 1)
        settings.draft?.routes["research"]?.limit = 1
        XCTAssertNotNil(settings.draft?.problem)
        settings.draft?.daily = 3
        XCTAssertNil(settings.draft?.problem)
        await settings.pauseOrResume()
        XCTAssertEqual(settings.saved?.paused, true)
        XCTAssertEqual(settings.draft?.daily, 3)
        await settings.save()
        XCTAssertEqual(settings.saved?.version, 3)
        XCTAssertFalse(settings.dirty)
        settings.select("light")
        await api.invalidate()
        await settings.save()
        XCTAssertTrue(settings.dirty)
        XCTAssertNotNil(settings.issue)
        await settings.load()
        XCTAssertEqual(settings.draft?.version, 4)
    }

    func testManualAnalysisRequiresNoteAndSavedPolicy() async throws {
        let api = SettingsTransport()
        let settings = AnalysisSettings(api: api, demo: false)
        await settings.load()
        XCTAssertFalse(settings.canRun)
        settings.note = "今日记录"
        XCTAssertTrue(settings.canRun)
        await api.dropNextResponse()
        await settings.start()
        let original = await api.submitted
        let first = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(original)) as? [String: Any])
        XCTAssertNotNil(settings.issue)
        XCTAssertEqual(settings.note, "今日记录")
        await settings.start()
        let request = await api.submitted
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request)) as? [String: Any])
        XCTAssertEqual(json["request_id"] as? String, first["request_id"] as? String)
        XCTAssertNotNil(json["request_id"])
        XCTAssertEqual(json["note"] as? String, "今日记录")
        XCTAssertEqual(json["version"] as? Int, 1)
        XCTAssertNil(json["scenario"])
        XCTAssertNil(json["model"])
        XCTAssertTrue(settings.note.isEmpty)
    }
}
