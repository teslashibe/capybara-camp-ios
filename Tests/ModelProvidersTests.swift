import Foundation

// Records each provider-* helper request and answers like the Go helper.
@MainActor final class ProviderHelperFixture {
    var requests: [(action: String, body: [String: Any])] = []
    var responses: [String: [Data]] = [:]
    func answer(_ action: String, _ json: String) { responses[action, default: []].append(Data(json.utf8)) }
    func call(_ action: String, _ input: Data) async throws -> Data {
        let body = try JSONSerialization.jsonObject(with: input) as? [String: Any] ?? [:]
        requests.append((action, body))
        guard var queued = responses[action], !queued.isEmpty else { throw CampError.message("Unexpected \(action)") }
        let next = queued.removeFirst(); responses[action] = queued
        if let raw = try? JSONSerialization.jsonObject(with: next) as? [String: Any], raw["type"] as? String == "error" { throw CampError.message(raw["message"] as? String ?? "") }
        return next
    }
}

@main struct ModelProvidersTests {
    @MainActor static func until(_ condition: () -> Bool, line: Int = #line) async throws {
        for _ in 0..<1000 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        preconditionFailure("Timed out waiting at line \(line)")
    }
    static func model(_ id: String, coding: Bool = false, efforts: [String] = []) -> String {
        "{\"id\":\"\(id)\",\"label\":\"\(id.uppercased())\",\"efforts\":\(efforts),\"context_window\":131072,\"vision\":false,\"coding\":\(coding)}"
    }
    static func profile(_ root: String, preset: String = "venice", id: String = "venice", name: String = "Venice AI", models: [String]) -> String {
        "{\"profile\":\"\(root)\",\"source_id\":\"Codex:\(root)\",\"preset\":\"\(preset)\",\"name\":\"\(name)\",\"provider_id\":\"\(id)\",\"base_url\":\"https://api.venice.ai/api/v1\",\"headers\":{},\"key_account\":\"\(id)@\(root)\",\"key_required\":\(preset != "custom"),\"models_updated_at\":\"2026-10-25T12:00:00Z\",\"default_model\":\"\(models.first ?? "")\",\"models\":[\(models.map { model($0) }.joined(separator: ","))]}"
    }
    static func records(_ url: URL) throws -> [[String: Any]] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return try text.split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
    }

    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("camp-providers-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent(".codex-venice"), custom = root.appendingPathComponent(".codex-custom-lab")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: true)
        let keys = ModelProviderKeys.store

        testCase("profile labels")
        // The helper's scan: a provider profile keeps provider Codex and adds a backend.
        let scan = """
        {"sessions":[{"id":"Codex:\(home.path):t1","sessionID":"t1","provider":"Codex","sourceID":"Codex:\(home.path)","sourceLabel":"Venice AI","root":"\(home.path)","title":"Refactor","cwd":"\(root.path)","updated":2,"path":"","accountID":"","archived":false,"model":"qwen3-coder","backend":{"preset":"venice","providerID":"venice","name":"Venice AI"}},
        {"id":"Codex:/tmp/.codex:t2","sessionID":"t2","provider":"Codex","sourceID":"Codex:/tmp/.codex","sourceLabel":".codex","root":"/tmp/.codex","title":"Plain","cwd":"/tmp","updated":1,"path":"","accountID":"","archived":false,"model":""}],
        "sources":[{"id":"Codex:\(home.path)","provider":"Codex","root":"\(home.path)","label":"Venice AI","count":1,"backend":{"preset":"venice","providerID":"venice","name":"Venice AI"}},
        {"id":"Codex:/tmp/.codex","provider":"Codex","root":"/tmp/.codex","label":".codex","count":1}],"errors":[]}
        """
        let imported = try JSONDecoder().decode(ImportResult.self, from: Data(scan.utf8))
        let venice = imported.sessions[0], plain = imported.sessions[1], source = imported.sources[0]
        precondition(venice.provider == "Codex" && venice.displayProvider == "Venice AI" && plain.displayProvider == "Codex")
        precondition(source.label == "Venice AI" && source.backend?.providerName == "Venice AI" && imported.sources[1].backend == nil)
        precondition(venice.backend?.keyAccount(root: venice.root) == "venice@" + home.path)
        let restoredSession = try JSONDecoder().decode(CampSession.self, from: JSONEncoder().encode(venice))
        precondition(restoredSession == venice, "The saved session index must keep the backend")
        let store = CampStore(stateDirectory: root.appendingPathComponent("state"), conversationProcess: { fixtureProcess("record-launch", [root.appendingPathComponent("launches.json").path]) })
        store.applyImport(imported)
        precondition(store.sessionCount("Codex") == 2, "A provider profile's sessions are still Codex sessions")
        store.sourceFilter = source.id
        precondition(store.filtered.map(\.id) == [venice.id])
        store.sourceFilter = "all"; store.search = "venice"
        precondition(store.filtered.map(\.id) == [venice.id], "Search matches the profile name")
        store.search = ""
        precondition(store.credentialSummary(venice) == "Uses your Venice AI API key" && store.credentialSummary(plain) == "Uses .codex login")
        precondition(CampCardProvider(provider: venice.provider, label: venice.displayProvider).label == "Venice AI")

        testCase("catalog-driven picker")
        let catalog = [ModelOption(id: "qwen3-coder", label: "Qwen 3 Coder", efforts: ["low", "medium", "high"], defaultEffort: "medium"), ModelOption(id: "glm-4.6", label: "GLM 4.6")]
        store.applyActivity(ActivityResult(activity: [], sessions: [], models: [source.id: catalog], errors: [:]))
        precondition(store.availableModels(venice).map(\.id) == ["qwen3-coder", "glm-4.6"])
        precondition(store.capabilities(venice).efforts == ["low", "medium", "high"] && store.capabilities(venice).speeds == ["standard"])
        store.tune(venice, effort: "high", speed: "fast")
        precondition(store.tuning(venice) == ModelTuning(), "A speed the catalog lacks must be refused")
        store.tune(venice, effort: "high")
        precondition(store.tuning(venice).effort == "high")
        let menu = ModelSettingsMenu(provider: "Codex", title: venice.title, sessionModel: venice.model, modelLabel: store.modelLabel(venice), models: store.availableModels(venice), caps: store.capabilities(venice), choice: store.tuning(venice), locked: false, backend: venice.backend, selectModel: { _ in }, tune: { _, _ in })
        precondition(!menu.showsSpeed, "Provider profiles hide speed tiers their catalog lacks")
        precondition(menu.displayedModel == "Qwen 3 Coder", "The picker shows the catalog's model name")
        let fast = ModelSettingsMenu(provider: "Codex", title: venice.title, sessionModel: "", modelLabel: "", models: [], caps: ModelOption(id: "x", label: "x", speeds: ["standard", "fast"]), choice: ModelTuning(), locked: false, backend: venice.backend, selectModel: { _ in }, tune: { _, _ in })
        let ordinary = ModelSettingsMenu(provider: "Codex", title: plain.title, sessionModel: "", modelLabel: "", models: [], caps: ModelOption(id: "x", label: "x"), choice: ModelTuning(), locked: false, selectModel: { _ in }, tune: { _, _ in })
        precondition(fast.showsSpeed && ordinary.showsSpeed)

        testCase("auto_review hidden")
        let review = PermissionSettings(sandbox: "workspace-write", approval: "on-request", reviewer: "auto_review")
        precondition(!review.valid(for: venice) && review.valid(for: plain))
        let permissionCatalog = PermissionCatalog(provider: "Codex", modes: [], profiles: [], sandboxes: ["read-only", "workspace-write"], approvals: ["on-request"], reviewers: ["user", "auto_review"], inherited: "Inherit", note: "")
        var selection = review
        let fields = PermissionFields(provider: "Codex", catalog: permissionCatalog, selection: .init(get: { selection }, set: { selection = $0 }), providerProfile: true)
        precondition(fields.reviewers == ["user"] && !fields.accepted)
        precondition(PermissionFields(provider: "Codex", catalog: permissionCatalog, selection: .constant(review)).reviewers == ["user", "auto_review"])
        store.executionContextReader = { s in ExecutionContext(fingerprint: String(repeating: "a", count: 64), cwd: s.cwd, profile: s.root, provider: s.provider, permissionSummary: "Fixture") }
        do { try await store.applyPermissions(review, session: venice, preview: false); preconditionFailure("auto_review was saved for a provider profile") }
        catch { precondition(error.localizedDescription == "Invalid provider permission settings") }

        testCase("missing key")
        precondition(!store.start(venice, prompt: "Hello", model: "", tuning: ModelTuning()))
        precondition(store.banner == "Add your Venice AI key in Settings > Model providers")
        precondition(store.bannerAction?.message == store.banner && store.bannerAction?.title == "Open Model providers")
        store.bannerAction?.perform()
        precondition(store.sourceSheet && store.sourceTab == "Models" && store.modelProviders.selectedID == home.path && store.modelProviders.replacingKey == home.path)
        store.sourceSheet = false
        precondition(store.conversations.isEmpty)

        testCase("key handoff")
        let launches = root.appendingPathComponent("launches.json")
        try keys.save("test-key-not-real", account: "venice@" + home.path, label: "Capybara Camp · Venice AI")
        precondition(store.start(venice, prompt: "Hello", model: "", tuning: ModelTuning()))
        try await until { store.conversations.isEmpty }
        precondition(store.start(plain, prompt: "Hello", model: "", tuning: ModelTuning()))
        try await until { store.conversations.isEmpty }
        // A teammate's request on an ordinary profile is marked; on a provider profile it never launches.
        precondition(store.start(plain, prompt: "For a teammate", model: "", tuning: ModelTuning(), notifyCompletion: false, localTools: false))
        try await until { store.conversations.isEmpty }
        precondition(!store.start(venice, prompt: "For a teammate", model: "", tuning: ModelTuning(), notifyCompletion: false, localTools: false))
        let sent = try records(launches)
        precondition(sent.count == 3)
        precondition(sent[0]["providerKey"] as? String == "test-key-not-real" && sent[0]["teammateRequest"] == nil)
        precondition((sent[0]["session"] as? [String: Any])?["backend"] as? [String: String] == ["preset": "venice", "providerID": "venice", "name": "Venice AI"])
        precondition(sent[1]["providerKey"] == nil && sent[1]["teammateRequest"] == nil, "An ordinary profile never receives a provider key")
        precondition(sent[2]["teammateRequest"] as? Bool == true && sent[2]["providerKey"] == nil)
        for name in ["models.json", "model-tuning.json", "queued-prompts.json", "session-index.json"] {
            let saved = (try? String(contentsOf: root.appendingPathComponent("state/" + name), encoding: .utf8)) ?? ""
            precondition(!saved.contains("test-key-not-real"), "\(name) holds the provider key")
        }
        // A custom endpoint may run without a key.
        let lab = CampSession(id: "Codex:\(custom.path):t3", sessionID: "t3", provider: "Codex", sourceID: "Codex:\(custom.path)", sourceLabel: "Lab", root: custom.path, title: "Local model", cwd: root.path, updated: 3, path: "", accountID: "", archived: false, backend: ModelProviderBackend(preset: "custom", providerID: "custom-lab", name: "Lab"))
        let keyless = LocalConversation(session: lab, history: [], prompt: "Hi")
        var keylessResult: ConversationResult?
        keyless.completed = { keylessResult = $0 }
        try keyless.start(prompt: "Hi", model: "", tuning: ModelTuning(), makeProcess: { fixtureProcess("record-launch", [launches.path]) })
        try await until { keylessResult != nil }
        let keylessLaunch = try records(launches).last
        precondition(keylessLaunch?["providerKey"] == nil)

        testCase("new session")
        let created = root.appendingPathComponent("created.json")
        let starter = CampStore(stateDirectory: root.appendingPathComponent("new-session"), conversationProcess: { fixtureProcess("new-session", [created.path]) })
        starter.applyImport(ImportResult(sessions: [], sources: [source], errors: []))
        starter.applyActivity(ActivityResult(activity: [], sessions: [], models: [source.id: catalog], errors: [:]))
        precondition(starter.newSessionProfiles.map(\.id) == [source.id], "A provider profile with no sessions can start one")
        starter.newSession(source.id)
        precondition(starter.newSessionSheet?.sourceID == source.id && starter.defaultNewSessionModel(source.id) == "qwen3-coder")
        precondition(!starter.startNewSession(source, cwd: root.appendingPathComponent("missing").path, model: "qwen3-coder", prompt: "Hello"))
        precondition(starter.newSessionError == "Choose a project folder on this Mac")
        precondition(starter.startNewSession(source, cwd: root.path, model: "glm-4.6", prompt: "Map the repository\nThen suggest tests"))
        precondition(starter.newSessionStarting != nil && starter.conversations.count == 1)
        let threadID = "Codex:\(home.path):22222222-2222-4222-8222-222222222222"
        try await until { starter.selectedID == threadID }
        precondition(starter.newSessionSheet == nil && starter.newSessionStarting == nil && starter.view == "Chat")
        let thread = starter.sessions.first { $0.id == threadID }
        precondition(thread?.sessionID == "22222222-2222-4222-8222-222222222222" && thread?.title == "Map the repository" && thread?.backend == source.backend && thread?.sourceLabel == "Venice AI")
        precondition(starter.modelChoices[threadID] == "glm-4.6", "The chosen model applies to the new session's next turns")
        try await until { starter.conversations.isEmpty }
        let request = try records(created)[0], requested = request["session"] as! [String: Any]
        precondition(request["newSession"] as? Bool == true && request["mode"] as? String == "chat" && request["executionApproved"] as? Bool == false)
        precondition(requested["sessionID"] as? String == "" && requested["root"] as? String == home.path && requested["cwd"] as? String == root.path && requested["provider"] as? String == "Codex")
        precondition(request["model"] as? String == "glm-4.6" && request["providerKey"] as? String == "test-key-not-real" && request["prompt"] as? String == "Map the repository\nThen suggest tests")
        // Without a key the sheet keeps the message and offers Settings.
        try keys.remove(account: "venice@" + home.path)
        precondition(!starter.startNewSession(source, cwd: root.path, model: "glm-4.6", prompt: "Again"))
        precondition(starter.newSessionError == "Add your Venice AI key in Settings > Model providers" && starter.newSessionNeedsKey?.profile == home.path)
        // A launch that fails before Codex starts the thread keeps the sheet open with its message.
        try keys.save("test-key-not-real", account: "venice@" + home.path, label: "Capybara Camp · Venice AI")
        let rejecting = CampStore(stateDirectory: root.appendingPathComponent("rejected"), conversationProcess: { fixtureProcess("rejected") })
        rejecting.applyImport(ImportResult(sessions: [], sources: [source], errors: []))
        rejecting.newSession(source.id)
        precondition(rejecting.startNewSession(source, cwd: root.path, model: "", prompt: "Hello"))
        try await until { rejecting.newSessionStarting == nil }
        precondition(rejecting.newSessionError == "Session ownership could not be verified" && rejecting.newSessionSheet != nil && rejecting.sessions.isEmpty && rejecting.conversations.isEmpty)

        testCase("settings flows")
        precondition(ModelProviders.recommended([ProviderModel(id: "a", label: "A"), ProviderModel(id: "b", label: "B", coding: true)]) == ["b", "a"])
        precondition(ModelProviders.recommended((0..<12).map { ProviderModel(id: "m\($0)", label: "M", coding: $0 % 2 == 0) }) == ["m0", "m2", "m4", "m6", "m8", "m10", "m1", "m3"])
        let parsed = try ModelProviders.headers("X-Org: lab\n\n  X-Team : core  ")
        precondition(parsed == ["X-Org": "lab", "X-Team": "core"])
        do { _ = try ModelProviders.headers("no colon"); preconditionFailure("A malformed header was accepted") } catch {}
        let helper = ProviderHelperFixture(), vault = MemoryModelProviderKeys()
        let providers = ModelProviders(keys: vault, call: { try await helper.call($0, $1) })
        var changes = 0
        providers.changed = { changes += 1 }
        let candidates = (1...10).map { model("m\($0)", coding: $0 > 5) }.joined(separator: ",")
        helper.answer("provider-check", "{\"ok\":false,\"code\":\"key_refused\",\"message\":\"The key was refused. Check it in the provider's dashboard\",\"detail\":\"invalid key\",\"step\":\"models\",\"status\":401,\"candidates\":[]}")
        let refused = await providers.add(preset: "venice", name: "", baseURL: "", headers: [:], model: "", key: " bad-key ")
        precondition(refused == nil)
        precondition(providers.error == "The key was refused. Check it in the provider's dashboard" && providers.detail == "invalid key")
        precondition(helper.requests.map(\.action) == ["provider-check"] && !vault.contains(account: "venice@" + home.path), "A failed check saves nothing")
        precondition(NSDictionary(dictionary: helper.requests[0].body).isEqual(to: ["draft": ["preset": "venice"], "key": "bad-key"]))
        helper.answer("provider-check", "{\"ok\":true,\"code\":\"ok\",\"message\":\"\",\"candidates\":[\(candidates)]}")
        helper.answer("provider-save", "{\"profile\":\(profile(home.path, models: ["m6", "m7", "m8", "m9", "m10", "m1", "m2", "m3"])),\"check\":{\"ok\":true,\"code\":\"ok\",\"message\":\"\",\"candidates\":[]}}")
        let added = await providers.add(preset: "venice", name: "Venice AI", baseURL: "", headers: [:], model: "", key: "test-key-not-real")
        precondition(added?.profile == home.path && providers.error.isEmpty && changes == 1)
        let save = helper.requests[2].body
        precondition(Set(save.keys) == ["preset", "name", "models", "key"] && save["models"] as? [String] == ["m6", "m7", "m8", "m9", "m10", "m1", "m2", "m3"])
        let savedKey = try vault.read(account: "venice@" + home.path)
        precondition(savedKey == "test-key-not-real" && providers.hasKey(added!))
        precondition(providers.selectedID == home.path && providers.choosingModels == home.path && providers.candidates[home.path]?.count == 10 && !providers.adding)
        // Custom endpoints send their URL, headers and typed model; a typed model leads.
        helper.answer("provider-check", "{\"ok\":true,\"code\":\"ok\",\"message\":\"\",\"candidates\":[]}")
        helper.answer("provider-save", "{\"profile\":\(profile(custom.path, preset: "custom", id: "custom-lab", name: "Lab", models: ["my-model"])),\"check\":null}")
        let lab2 = await providers.add(preset: "custom", name: "Lab", baseURL: "http://127.0.0.1:8080/v1", headers: ["X-Org": "lab"], model: "my-model", key: "")
        precondition(lab2 != nil)
        let customCheck = helper.requests[3].body, customSave = helper.requests[4].body
        precondition(NSDictionary(dictionary: customCheck).isEqual(to: ["draft": ["preset": "custom", "name": "Lab", "base_url": "http://127.0.0.1:8080/v1", "headers": ["X-Org": "lab"]], "model": "my-model"]))
        precondition(customSave["models"] as? [String] == ["my-model"] && customSave["key"] == nil && !vault.contains(account: "custom-lab@" + custom.path))
        // Model choices read the key from the Keychain and send it only in "key".
        providers.selectedID = home.path
        helper.answer("provider-models", "{\"profile\":\(profile(home.path, models: ["m7", "m6"])),\"candidates\":[\(candidates)],\"selected\":[\"m7\",\"m6\"]}")
        let savedModels = await providers.saveModels(added!, ids: ["m7", "m6"])
        precondition(savedModels)
        precondition(NSDictionary(dictionary: helper.requests[5].body).isEqual(to: ["profile": home.path, "key": "test-key-not-real", "models": ["m7", "m6"]]))
        precondition(providers.selection?.defaultModel == "m7" && providers.notice == "Saved 2 models" && providers.choosingModels.isEmpty)
        let savedNone = await providers.saveModels(added!, ids: [])
        precondition(!savedNone && providers.error == "Choose at least one model")
        // Refresh keeps the saved models the provider still offers.
        helper.answer("provider-models", "{\"profile\":\(profile(home.path, models: ["m7", "gone"])),\"candidates\":[\(candidates)],\"selected\":[\"m7\",\"gone\"]}")
        helper.answer("provider-models", "{\"profile\":\(profile(home.path, models: ["m7"])),\"candidates\":[\(candidates)],\"selected\":[\"m7\"]}")
        let refreshed = await providers.refreshModels(added!)
        precondition(refreshed)
        precondition(helper.requests[6].body["models"] == nil && helper.requests[7].body["models"] as? [String] == ["m7"] && providers.notice == "Models refreshed · 1 model")
        // Replacing a key checks it through provider-save before the Keychain changes.
        helper.answer("provider-save", "{\"type\":\"error\",\"message\":\"The key was refused. Check it in the provider's dashboard\"}")
        let wrongKey = await providers.replaceKey(added!, key: "wrong")
        precondition(!wrongKey)
        let keptKey = try vault.read(account: "venice@" + home.path)
        precondition(keptKey == "test-key-not-real")
        helper.answer("provider-save", "{\"profile\":\(profile(home.path, models: ["m7"])),\"check\":{\"ok\":true,\"code\":\"ok\",\"message\":\"\",\"candidates\":[]}}")
        providers.replacingKey = home.path
        let replaced = await providers.replaceKey(added!, key: "next-test-key")
        precondition(replaced)
        precondition(NSDictionary(dictionary: helper.requests[9].body).isEqual(to: ["profile": home.path, "key": "next-test-key"]))
        let nextKey = try vault.read(account: "venice@" + home.path)
        precondition(nextKey == "next-test-key" && providers.replacingKey.isEmpty)
        // A missing key stops before the helper and opens the key field.
        try vault.remove(account: "venice@" + home.path)
        let calls = helper.requests.count
        let loaded = await providers.loadCandidates(added!)
        precondition(!loaded)
        precondition(helper.requests.count == calls && providers.error == "Add a key for Venice AI first" && providers.replacingKey == home.path)
        // Removing unregisters the profile and deletes its key.
        try vault.save("next-test-key", account: "venice@" + home.path, label: "Capybara Camp · Venice AI")
        helper.answer("provider-remove", "{\"ok\":true}")
        let removed = await providers.remove(added!)
        precondition(removed)
        precondition(helper.requests.last?.action == "provider-remove" && NSDictionary(dictionary: helper.requests.last!.body).isEqual(to: ["profile": home.path]))
        precondition(!vault.contains(account: "venice@" + home.path) && !providers.profiles.contains { $0.profile == home.path })
        helper.answer("provider-profiles", "{\"profiles\":[\(profile(custom.path, preset: "custom", id: "custom-lab", name: "Lab", models: ["my-model"]))]}")
        await providers.refresh()
        precondition(providers.profiles.map(\.name) == ["Lab"] && providers.profiles[0].models.map(\.id) == ["my-model"] && !providers.profiles[0].keyRequired)
        for request in helper.requests {
            let keyed = request.body.filter { $0.key != "key" }
            precondition(!String(describing: keyed).contains("test-key"), "A key left the key field")
        }
        precondition(Bridge.activeProcesses.isEmpty)
        print("ModelProvidersTests passed")
    }
}
