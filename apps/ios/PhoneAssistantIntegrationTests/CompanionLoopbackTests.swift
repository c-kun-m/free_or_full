import Combine
import Foundation
import XCTest
@testable import PhoneAssistant

// Included only by scripts/check-ios-loopback.py in an ephemeral simulator project.
// Pairing material is generated per run, never saved to the Keychain.
@MainActor
final class CompanionLoopbackTests: XCTestCase {
    private struct Fixture: Decodable {
        let address, fingerprint, code: String
    }
    private struct Edit: Encodable {
        let version: Int
        let text: String
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let timeout = ContinuousClock.now + .seconds(8)
        while !condition() {
            if ContinuousClock.now >= timeout { throw ClientError.message("模拟器未收到预期的服务事件") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func readFixture(_ name: String) throws -> Fixture {
        let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "json"))
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: file))
        guard fixture.address.hasPrefix("https://127.0.0.1:"),
              let port = UInt16(fixture.address.dropFirst("https://127.0.0.1:".count)), port > 0 else {
            throw ClientError.message("The simulator fixture must be on loopback")
        }
        return fixture
    }

    private func currentWindow() -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        format.dateFormat = "HH:mm"
        return format.string(from: Date().addingTimeInterval(-60))
    }

    private func firstDraft(_ api: any CompanionTransport) async throws -> MemoryEntry {
        for _ in 0..<100 {
            let entries = try await api.get("v2/memories", as: [MemoryEntry].self)
            if let entry = entries.first { return entry }
            try await Task.sleep(for: .milliseconds(40))
        }
        throw ClientError.message("No scheduled draft was published")
    }

    func testLibraryRestrictionSurvivesConfirmationAndQuota() async throws {
        let fixture = try readFixture("LocalResearch")
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var stored: ConnectionConfig?
        var cleared = false
        let model = AssistantModel(cacheURL: cache, clearCredentials: { cleared = true }, saveCredentials: { stored = $0 })
        defer {
            model.pause()
            try? FileManager.default.removeItem(at: cache)
        }
        let paired = await model.pair(address: fixture.address, fingerprint: fixture.fingerprint, code: fixture.code)
        guard paired else { return XCTFail(model.error ?? "Pairing failed") }
        try await waitUntil { model.isConnected }
        XCTAssertFalse(model.isDemo)
        XCTAssertNil(model.chatModel)
        let api = try XCTUnwrap(model.api)
        let settings = AnalysisSettings(api: api, demo: false)
        await settings.load()
        XCTAssertEqual(settings.host?.library, true)
        XCTAssertEqual(settings.host?.daily_fen, 500)
        XCTAssertEqual(settings.price?.minimumFen, 211)
        XCTAssertEqual(settings.usd?.prices.map(\.minimum), [3, 37])
        XCTAssertEqual(settings.host?.monthly_cents, 300)
        XCTAssertFalse(settings.draft?.visibleModels.contains(where: AnalysisPolicy.isCloud) ?? true)
        settings.select("standard")
        settings.draft?.dream_enabled = true
        settings.draft?.dream_at = currentWindow()
        settings.draft?.library_daily = 1
        // Validation must prevent combining the local tool and a cloud route.
        settings.draft?.routes["research"]?.model = AnalysisPolicy.flash
        XCTAssertNotNil(settings.validation)
        settings.draft?.routes["research"]?.model = "gemini/gemini-3.1-flash-lite"
        XCTAssertNotNil(settings.validation)
        settings.draft?.routes["research"]?.model = "builtin/extractive"
        XCTAssertNil(settings.validation)
        await settings.save()
        guard settings.issue == nil, settings.saved?.price_id == nil,
              settings.saved?.routes["research"]?.model == "builtin/extractive" else {
            return XCTFail("Expected a local research policy")
        }
        _ = try await api.post("v2/dreams/sources", body: [
            "request_id": UUID().uuidString, "category": "research", "text": "红茶产地"
        ], as: DreamSource.self)
        let draft = try await firstDraft(api)
        XCTAssertTrue(draft.text.contains("tea.md"))
        XCTAssertFalse(draft.text.contains("alias.md"))
        XCTAssertFalse(draft.text.contains("禁止引用"))
        XCTAssertEqual(draft.local_only, true)
        let approved = try await api.put("v2/memories/" + draft.id, body: Edit(version: draft.version, text: "红茶产地笔记"), as: MemoryEntry.self)
        XCTAssertEqual(approved.local_only, true)
        settings.note = "红茶的资料"
        settings.category = "research"
        await settings.start()
        await settings.monitor()
        XCTAssertEqual(settings.latest?.reason, "library_daily")
        XCTAssertEqual(settings.usage?.library_today, 1)
        XCTAssertEqual(settings.usage?.month_micro, 0)
        XCTAssertEqual(settings.usage?.usd_month_micro, 0)
        print("iOS loopback verified local documents, excluded symlinks and checked budget")
        XCTAssertTrue(model.supportsRevocation)
        XCTAssertNotNil(model.deviceID)
        let stale = try CompanionAPI(config: XCTUnwrap(stored))
        let book = DayBook(url: nil)
        let binding = try XCTUnwrap(model.bookBinding)
        try await book.enableMirror(binding: binding)
        model.draft = "old device"
        try await model.unpair(revoke: true, book: book)
        XCTAssertTrue(cleared)
        XCTAssertFalse(model.isPaired)
        XCTAssertNil(model.api)
        XCTAssertNil(model.deviceID)
        XCTAssertTrue(model.draft.isEmpty)
        let status = try await book.mirrorStatus()
        XCTAssertFalse(status.enabled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
        do {
            _ = try await stale.get("v1/info", as: ServiceInfo.self)
            XCTFail("Revoked device still authorized")
        } catch ClientError.http(401, _) {}
        await stale.close()
        print("iOS loopback verified self-revocation, local cleanup and old credential rejection")
    }

    func testPinnedPairingDreamingRecallAndInterruption() async throws {
        let fixture = try readFixture("Loopback")
        let wrong = try CompanionAPI(config: .init(address: fixture.address, fingerprint: String(repeating: "0", count: 64), token: ""))
        do {
            _ = try await wrong.get("health", as: [String: Int].self)
            XCTFail("Trusted the wrong certificate")
        } catch ClientError.certificateMismatch {
            // Only an explicit pin rejection satisfies this check.
        }
        await wrong.close()
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AssistantModel(cacheURL: cache, saveCredentials: { _ in })
        defer {
            model.pause()
            try? FileManager.default.removeItem(at: cache)
        }
        let paired = await model.pair(address: fixture.address, fingerprint: fixture.fingerprint, code: fixture.code)
        guard paired else { return XCTFail(model.error ?? "Pairing failed") }
        try await waitUntil { model.isConnected }
        print("iOS loopback verified TLS and pairing")
        guard model.isDemo && model.hasMemory else { return XCTFail("Expected local demo with memory") }
        let api = try XCTUnwrap(model.api)
        let settings = AnalysisSettings(api: api, demo: true)
        await settings.load()
        XCTAssertNil(settings.issue)
        XCTAssertEqual(settings.saved?.enabled, false)
        XCTAssertEqual(settings.usage?.today, 0)
        let source = try await api.post("v2/dreams/sources", body: [
            "request_id": UUID().uuidString, "category": "memory", "text": "我喜欢燕麦咖啡"
        ], as: DreamSource.self)

        settings.select("light")
        settings.draft?.dream_enabled = true
        settings.draft?.dream_at = currentWindow()
        settings.draft?.daily = 1
        settings.draft?.routes["memory"]?.limit = 1
        settings.draft?.routes["reflection"]?.limit = 0
        XCTAssertNil(settings.validation)
        await settings.save()
        XCTAssertNil(settings.issue)
        let draft = try await firstDraft(api)
        XCTAssertFalse(draft.confirmed)
        let run = try XCTUnwrap(draft.run_id)
        let sources = try await api.get("v2/runs/" + run + "/sources", as: [DreamSource].self)
        XCTAssertEqual(sources.map(\.id), [source.id])
        print("iOS loopback verified scheduled draft with sources")
        let saved = try await api.put("v2/memories/" + draft.id, body: Edit(version: draft.version, text: "燕麦咖啡加冰"), as: MemoryEntry.self)
        XCTAssertTrue(saved.confirmed)
        await settings.load()
        XCTAssertEqual(settings.usage?.today, 1)
        await settings.start()
        await settings.monitor()
        XCTAssertEqual(settings.latest?.reason, "daily")
        XCTAssertEqual(settings.usage?.today, 1)
        await settings.pauseOrResume()
        XCTAssertEqual(settings.saved?.paused, true)
        print("iOS loopback verified quota and pause")

        let target = try XCTUnwrap(model.focusedTarget)
        XCTAssertEqual(model.nextContext, .regular)
        model.nextContext = .focused(target)
        model.draft = "咖啡口味是什么"
        await model.send()
        try await waitUntil { model.chats.first?.recall_route == "focused" && model.chats.first?.status == "succeeded" }
        XCTAssertTrue(model.chats.first?.output.contains("燕麦咖啡加冰") == true)
        XCTAssertEqual(model.nextContext, .regular)
        model.nextContext = .focused(target)
        model.draft = "我的储物柜编号"
        await model.send()
        try await waitUntil { model.chats.first?.recall_route == "focused_empty" && model.chats.first?.status == "succeeded" }
        XCTAssertFalse(model.chats.first?.output.contains("燕麦咖啡加冰") == true)
        XCTAssertEqual(model.nextContext, .regular)
        print("iOS loopback verified one-turn focused recall and empty evidence")

        model.nextContext = .recall
        model.draft = "咖啡怎么喝"
        await model.send()
        try await waitUntil { model.chats.first?.status == "succeeded" }
        XCTAssertTrue(model.chats.first?.output.contains("燕麦咖啡加冰") == true)
        XCTAssertEqual(model.nextContext, .regular)
        model.draft = "咖啡怎么喝"
        await model.send()
        try await waitUntil { model.chats.first?.status == "succeeded" }
        XCTAssertFalse(model.chats.first?.output.contains("燕麦咖啡加冰") == true)

        model.draft = "hold"
        await model.send()
        try await waitUntil { model.chats.first?.isRunning == true && model.chats.first?.output.isEmpty == false }
        await model.interruptReply()
        try await waitUntil { model.chats.first?.status == "cancelled" }
        await model.reconnect()
        try await waitUntil { model.isConnected }
        XCTAssertEqual(model.chats.first?.status, "cancelled")
        print("iOS loopback verified recall, WSS, interruption and reconnect")
        let removed = try await api.post("v2/memories/" + draft.id + "/commands", body: ["action": "delete"], as: Acceptance.self)
        XCTAssertTrue(removed.accepted)
        let after = try await api.get("v2/memories", as: [MemoryEntry].self)
        XCTAssertTrue(after.isEmpty)
        print("iOS loopback verified deletion")
        let early = ChatCommand(request_id: UUID().uuidString, prompt: "hold", conversation_id: nil, model_id: "demo-economy")
        let stopped = try await api.post("v2/chat-stops", body: ["request_id":early.request_id], as: ChatStop.self)
        XCTAssertTrue(stopped.accepted)
        XCTAssertEqual(stopped.request_id, early.request_id)
        XCTAssertNil(stopped.chat)
        do {
            _ = try await api.post("v1/chats", body: early, as: ChatTurnRecord.self)
            XCTFail("A delayed request ran despite a confirmed interruption")
        } catch ClientError.http(409, _) {}
        XCTAssertTrue(model.supportsBook)
        try await verifyBookSync(api, binding: XCTUnwrap(model.bookBinding))
        try await sampleChatLatency(api)
        let service = GoalService(api: api)
        var plan = GoalInput()
        plan.method = "checklist"
        plan.title = "起草计划；复核计划"
        var goal = try await service.save(plan, editing: nil)
        let again = try await service.save(plan, editing: nil)
        XCTAssertEqual(again.id, goal.id)
        XCTAssertEqual(goal.steps.count, 2)
        goal = try await service.perform("check", goal: goal, policy: nil)
        XCTAssertEqual(goal.completed, 1)
        goal = try await service.perform("pause", goal: goal, policy: nil)
        XCTAssertEqual(goal.state, "paused")
        goal = try await service.perform("resume", goal: goal, policy: nil)
        goal = try await service.perform("check", goal: goal, policy: nil)
        XCTAssertEqual(goal.state, "done")
        try await service.delete(goal)
        settings.select("standard")
        settings.draft?.paused = false
        settings.draft?.enabled = true
        await settings.save()
        XCTAssertNil(settings.issue)
        let policy = try await service.policy()
        plan = GoalInput()
        plan.title = "为短途徒步列一份行李清单"
        goal = try await service.save(plan, editing: nil)
        let response = try await service.perform("run", goal: goal, policy: policy)
        for _ in 0..<60 {
            goal = try await service.detail(response.id)
            if goal.state != "running" { break }
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(goal.state, "done", goal.reason ?? "")
        XCTAssertFalse(goal.steps.first?.result?.isEmpty ?? true)
        XCTAssertTrue(model.supportsResearchNotices)
        let previews = try await service.notices()
        XCTAssertEqual(previews.count, 1)
        let notice = try XCTUnwrap(previews.first)
        XCTAssertTrue(notice.matches(goal))
        XCTAssertEqual(notice.title, plan.title)
        try await service.delete(goal)
        let noPreviews = try await service.notices()
        XCTAssertTrue(noPreviews.isEmpty)
        print("iOS loopback verified research notices and deletion")
        let remaining = try await service.list()
        XCTAssertTrue(remaining.isEmpty)
        print("iOS loopback verified manual and background goals")
        try await verifyConflicts(api)
        try await verifyGrowth(api)
        await api.close()
    }

    private func verifyConflicts(_ api: any CompanionTransport) async throws {
        struct Create: Encodable {
            let text: String
            var version = 0
            var profile: MemoryProfile
        }
        struct Resolve: Encodable {
            var action = "choose"
            let version: Int
            let other: String
            let other_version: Int
        }
        struct Related: Decodable { let reason: String; let entry: MemoryEntry }
        var p = MemoryProfile()
        p.kind = "preference"
        p.tags = ["早餐", "早餐", "饮料"]
        let old = try await api.post("v2/memories", body: Create(text: "我喜欢牛奶", profile: p), as: MemoryEntry.self)
        XCTAssertEqual(old.profile?.tags.count, 2)
        p.private = true
        let new = try await api.post("v2/memories", body: Create(text: "我不喜欢牛奶", profile: p), as: MemoryEntry.self)
        XCTAssertEqual(new.contested, true)
        let found = try await api.post("v2/memories/search", body: MemorySearch(q: "早餐", filter: "review", offset: 0), as: [MemoryEntry].self)
        XCTAssertEqual(found.count, 2)
        XCTAssertTrue(found.allSatisfy { !$0.available })
        let rel = try await api.get("v2/memories/" + new.id + "/related", as: [Related].self)
        XCTAssertEqual(rel.first?.entry.id, old.id)
        XCTAssertEqual(rel.first?.reason, "conflict")
        let chosen = try await api.post("v2/memories/" + new.id + "/manage",
            body: Resolve(version: new.version, other: old.id, other_version: old.version), as: MemoryEntry.self)
        XCTAssertTrue(chosen.available)
        XCTAssertFalse(chosen.offlineAllowed)
        let past = try await api.get("v2/memories/" + old.id, as: MemoryEntry.self)
        XCTAssertTrue(past.archived == true)
        print("iOS loopback verified conflict review, privacy and supersession")
    }

    private func verifyGrowth(_ api: any CompanionTransport) async throws {
        let original = try await api.get("v2/persona", as: PersonaSnapshot.self)
        var config = original.settings
        config.enabled = true
        config.growth = true
        config.opinions = true
        config.apply([2, 3, 4, 2])
        _ = try await api.put("v2/persona", body: config, as: PersonaSnapshot.self)
        var settings = try await GoalService(api: api).policy()
        settings.dream_enabled = true
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(secondsFromGMT: 8 * 3600)
        f.dateFormat = "HH:mm"
        settings.dream_at = f.string(from: Date().addingTimeInterval(7200))
        settings.suggest_goals = true
        settings = try await api.put("v2/background/policy", body: settings, as: AnalysisPolicy.self)
        for (lane, text) in [("reflection","请回答短一点"), ("research","我想研究咖啡的冲泡方式")] {
            _ = try await api.post("v2/dreams/sources", body: ["request_id":UUID().uuidString,
                "category":lane, "text":text], as: DreamSource.self)
            let request = AdvanceDream(category: lane, version: settings.version)
            var result = try await api.post("v2/dreams/advance", body: request, as: AnalysisRun.self)
            for _ in 0..<30 {
                if !result.active { break }
                try await Task.sleep(for: .milliseconds(30))
                result = try await api.get("v2/runs/" + result.id, as: AnalysisRun.self)
            }
            XCTAssertEqual(result.status, "succeeded", result.label)
        }
        let report = try await api.get("v2/dreams/report", as: DreamReport.self)
        XCTAssertEqual(report.pending, 2)
        XCTAssertEqual(report.changes, 1)
        XCTAssertEqual(report.proposed, 1)
        XCTAssertEqual(report.days.count, 7)
        XCTAssertTrue(report.runs.first?.manual == true)
        let profile = try await api.get("v2/persona", as: PersonaSnapshot.self)
        let event = try XCTUnwrap(profile.events.first)
        XCTAssertEqual(event.axis, "detail")
        let accept = PersonaCommand(version: profile.settings.version, id: event.id, action: "accept")
        let changed = try await api.post("v2/persona/commands", body: accept, as: PersonaSnapshot.self)
        XCTAssertEqual(changed.current["detail"], 2)
        let undo = PersonaCommand(version: changed.settings.version, id: event.id, action: "revert")
        let reverted = try await api.post("v2/persona/commands", body: undo, as: PersonaSnapshot.self)
        XCTAssertEqual(reverted.current["detail"], 3)
        print("iOS loopback verified Dreaming report, proposed goal, growth and rollback")
    }

    private func verifyBookSync(_ api: any CompanionTransport, binding: String) async throws {
        let phone = DayBook(url: nil)
        let remote = CompanionBook(api: api)
        let sync = BookReplicator(book: phone, remote: remote)
        let one = Expense(title: "午饭", fen: 3800, kind: .food)
        var fresh = try await phone.save([one])[0]
        try await sync.exchange(for: binding)
        let empty = try await remote.pull(after: 0)
        XCTAssertTrue(empty.changes.isEmpty)
        try await phone.enableMirror(binding: binding)
        let active = try await phone.session(binding)
        let original = try await phone.pendingBatch(XCTUnwrap(active))
        _ = try await remote.push(original) // Simulate losing the server response.
        fresh.fen = 2800
        _ = try await phone.save([fresh])
        try await sync.exchange(for: binding)
        let replay = try await remote.push(original)
        XCTAssertEqual(replay.receipts.first?.version, 1)
        let server = try await remote.pull(after: 0)
        XCTAssertEqual(server.changes.map(\.entry?.fen), [2800])
        let local = try await phone.list(Expense.self)
        XCTAssertEqual(local.map(\.fen), [2800])
        let meta = try await phone.mirrorStatus()
        XCTAssertEqual(meta.pending, 0)
        XCTAssertEqual(meta.cursor, 2)
        try await phone.remove(local[0])
        try await sync.exchange(for: binding)
        let final = try await remote.pull(after: 2)
        XCTAssertEqual(final.changes.count, 1)
        XCTAssertTrue(final.changes[0].deleted)
        XCTAssertNil(final.changes[0].entry)
        print("iOS loopback verified local privacy, lost expense response, correction, retry and tombstone")
    }

    // Only the first hop (Shortcuts providing notification fields) is
    // synthetic. All accounting, sync and retry decisions use the app code.
    func testOnlyReviewedPaymentSignalsReachThePairedBook() async throws {
        let fixture = try readFixture("PaymentSync")
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AssistantModel(cacheURL: cache, saveCredentials: { _ in })
        defer { model.pause(); try? FileManager.default.removeItem(at: cache) }
        guard await model.pair(address: fixture.address, fingerprint: fixture.fingerprint, code: fixture.code)
        else { return XCTFail(model.error ?? "Pairing failed") }
        try await waitUntil { model.isConnected && model.supportsBook }
        let binding = try XCTUnwrap(model.bookBinding)
        let book = DayBook(url: nil)
        let remote = CompanionBook(api: try XCTUnwrap(model.api))
        let sync = BookReplicator(book: book, remote: remote)
        try await book.enableMirror(binding: binding)
        let delivery = UUID().uuidString
        let marker = "SYNTHETIC_INBOX_ONLY"
        let intent = ReceivePaymentIntent()
        intent.source = .wechat
        intent.notificationTitle = "微信支付"
        intent.deliveryID = delivery
        intent.body = "实付 25.00 元，商户：" + marker
        let off = await intent.receive(book: book, available: true)
        XCTAssertEqual(off, .disabled)
        try await book.setPaymentSource(.wechat, enabled: true)
        try await book.setPaymentSource(.bank, enabled: true)
        let locked = await intent.receive(book: book, available: false)
        XCTAssertEqual(locked, .unavailable)
        let first = await intent.receive(book: book, available: true)
        XCTAssertEqual(first, .accepted)
        let replay = await intent.receive(book: book, available: true)
        XCTAssertEqual(replay, .replay)
        let bank = ReceivePaymentIntent()
        bank.source = .bank
        bank.body = "微信支付 扣款成功 12.50 元"
        let bankPaid = await bank.receive(book: book, available: true)
        XCTAssertEqual(bankPaid, .accepted)
        bank.body = "退款到账 5 元"
        let refund = await bank.receive(book: book, available: true)
        XCTAssertEqual(refund, .accepted)
        for _ in 0..<2 {
            bank.body = "已扣款 6 元"
            let sameAmount = await bank.receive(book: book, available: true)
            XCTAssertEqual(sameAmount, .accepted)
        }
        bank.body = "验证码 123456，已扣款 8 元"
        let blocked = await bank.receive(book: book, available: true)
        XCTAssertEqual(blocked, .ignored)
        let waiting = try await book.paymentInbox()
        XCTAssertEqual(waiting.items.count, 5)
        let lease = try await book.session(binding)
        let pending = try await book.pendingBatch(XCTUnwrap(lease))
        XCTAssertTrue(pending.operations.isEmpty)
        try await sync.exchange(for: binding)
        let before = try await remote.pull(after: 0)
        XCTAssertTrue(before.changes.isEmpty)
        let review = try XCTUnwrap(waiting.batchDraft)
        XCTAssertEqual(review.entries.map(\.fen).sorted(), [1250, 2500])
        try await DayModel(book: book).save(review.entries, from: review)
        let batch = try await book.pendingBatch(XCTUnwrap(lease))
        XCTAssertEqual(batch.operations.count, 2)
        let wire = String(decoding: try JSONEncoder().encode(batch), as: UTF8.self)
        for privateValue in [delivery, marker, "微信", "wechat", "channel", "已扣款", "退款到账", "验证码"] {
            XCTAssertFalse(wire.contains(privateValue))
        }
        XCTAssertTrue(batch.operations.allSatisfy { $0.entry?.title == "日常消费" })
        let onPhone = try await book.list(Expense.self)
        XCTAssertEqual(onPhone.map(\.channel), [.wechat, .wechat])
        // Lose a complete HTTPS acknowledgement. Reconcile after reconnect,
        // then retry both the incoming App Intent and the original HTTP batch.
        let written = try await remote.push(batch)
        XCTAssertEqual(written.receipts.count, 2)
        await model.reconnect()
        try await waitUntil { model.isConnected }
        try await sync.exchange(for: binding)
        let duplicate = await intent.receive(book: book, available: true)
        XCTAssertEqual(duplicate, .replay)
        let again = try await remote.push(batch)
        XCTAssertEqual(again.receipts, written.receipts)
        try await sync.exchange(for: binding)
        let final = try await remote.pull(after: 0)
        XCTAssertEqual(final.changes.count, 2)
        XCTAssertEqual(final.changes.compactMap(\.entry?.fen).sorted(), [1250, 2500])
        XCTAssertTrue(final.changes.allSatisfy { $0.entry?.source == "import" && $0.version == 1 })
        let status = try await book.mirrorStatus()
        XCTAssertEqual(status.pending, 0)
        XCTAssertEqual(status.conflicts, 0)
        let left = try await book.paymentInbox()
        XCTAssertEqual(left.items.count, 3)
        XCTAssertEqual(left.items.filter(\.possibleDuplicate).count, 2)
        XCTAssertEqual(left.items.filter { $0.match.direction == .refund }.count, 1)
        try await book.clearPayments()
        try await sync.exchange(for: binding)
        let afterClear = try await remote.pull(after: 0)
        XCTAssertEqual(afterClear, final)
        print("iOS loopback payment accepted=5 unreviewedOnHost=0 confirmed=2 totalFen=3750 duplicateCandidates=2 refunds=1 replayedWithoutExtraWrites=true")
    }

    func testVisibleTextTimingAndInterruptAfterFirstContent() async throws {
        let fixture = try readFixture("Delivery")
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let model = AssistantModel(cacheURL: cache, saveCredentials: { _ in })
        defer { model.pause(); try? FileManager.default.removeItem(at: cache) }
        guard await model.pair(address: fixture.address, fingerprint: fixture.fingerprint, code: fixture.code)
        else { return XCTFail(model.error ?? "Pairing failed") }
        try await waitUntil { model.isConnected }
        var times: [(first: Double, complete: Double)] = []
        var partials = 0
        for index in 0...100 {
            let prompt = "行程\(index) 带水杯"
            model.draft = prompt
            var first: UInt64?
            var ended: UInt64?
            var partial = false
            // Capture when the view model publishes the actual text. Polling
            // only waits for completion and is not part of either clock.
            let token = model.$chats.sink { turns in
                guard let turn = turns.first(where: { $0.prompt == prompt }),
                      !turn.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                let now = DispatchTime.now().uptimeNanoseconds
                if first == nil { first = now; partial = turn.isRunning }
                if !turn.isRunning && ended == nil { ended = now }
            }
            defer { token.cancel() }
            let start = DispatchTime.now().uptimeNanoseconds
            await model.send()
            try await waitUntil { ended != nil }
            let turn = try XCTUnwrap(model.chats.first { $0.prompt == prompt })
            XCTAssertEqual(turn.status, "succeeded")
            XCTAssertEqual(turn.output, "模拟回复：" + prompt + " ")
            let visible = try XCTUnwrap(first)
            let finished = try XCTUnwrap(ended)
            guard start <= visible, visible <= finished else { return XCTFail("invalid timeline") }
            if index > 0 {
                times.append((Double(visible - start) / 1e6, Double(finished - start) / 1e6))
                if partial { partials += 1 }
            }
        }
        XCTAssertGreaterThan(partials, 0)
        for (label, values) in [("firstText", times.map(\.first)), ("finalText", times.map(\.complete))] {
            let sorted = values.sorted()
            print(String(format: "iOS loopback %@ n=100 P50=%.3fms P95=%.3fms max=%.3fms partial=%d",
                         label, sorted[49], sorted[94], sorted[99], partials))
        }
        var stoppedIDs = Set<String>()
        for _ in 0..<10 {
            model.draft = "hold"
            await model.send(narrate: true)
            try await waitUntil { model.narration?.text.isEmpty == false }
            let turn = try XCTUnwrap(model.chats.first { $0.isRunning })
            XCTAssertTrue(stoppedIDs.insert(turn.id).inserted)
            await model.interruptReply()
            XCTAssertNil(model.narration)
            try await waitUntil { model.chats.first { $0.id == turn.id }?.status == "cancelled" }
        }
        await model.reconnect()
        try await waitUntil { model.isConnected }
        let reloaded = model.chats.filter { stoppedIDs.contains($0.id) }
        XCTAssertEqual(reloaded.count, 10)
        XCTAssertTrue(reloaded.allSatisfy { $0.status == "cancelled" && $0.output == "模拟回复：" })
        print("iOS loopback stoppedAfterFirstText=10 reconnectChecked=10")
    }

    private func sampleChatLatency(_ api: any CompanionTransport) async throws {
        var acceptance: [Double] = []
        var cancellation: [Double] = []
        for index in 0...100 {
            let message = ChatCommand(request_id: UUID().uuidString, prompt: "hold", conversation_id: nil, model_id: "demo-economy")
            let start = DispatchTime.now().uptimeNanoseconds
            let turn: ChatTurnRecord
            do { turn = try await api.post("v1/chats", body: message, as: ChatTurnRecord.self) }
            catch {
                print("iOS loopback acceptance failure at \(index), cancelled task \(Task.isCancelled)")
                throw error
            }
            let received = DispatchTime.now().uptimeNanoseconds
            let stopped: ChatTurnRecord
            do { stopped = try await api.post("v1/chats/" + turn.id + "/cancel", body: [String: String](), as: ChatTurnRecord.self) }
            catch {
                print("iOS loopback cancel failure at \(index), cancelled task \(Task.isCancelled)")
                throw error
            }
            let done = DispatchTime.now().uptimeNanoseconds
            XCTAssertEqual(stopped.status, "cancelled")
            if index > 0 {
                acceptance.append(Double(received - start) / 1e6)
                cancellation.append(Double(done - received) / 1e6)
            }
        }
        for (label, values) in [("accept", acceptance), ("cancel", cancellation)] {
            let sorted = values.sorted()
            print(String(format: "iOS loopback %@ n=100 P50=%.3fms P95=%.3fms max=%.3fms", label, sorted[49], sorted[94], sorted[99]))
        }
    }
}
