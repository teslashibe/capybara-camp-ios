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
        {"sessions":[{"id":"Codex:\(home.path):t1","sessionID":"t1","provider":"Codex","sourceID":"Codex:\(home.path)","sourceLabel":"Venice AI","root":"\(home.path)","title":"Refactor","cwd":"\(root.path)","updated":2,"path":"","accountID":"","archived":false,"model":"qwen3-coder","backend":{"preset":"venice","providerID":"venice","name":"Venice AI","keyAccount":"venice@\(home.path)"}},
        {"id":"Codex:/tmp/.codex:t2","sessionID":"t2","provider":"Codex","sourceID":"Codex:/tmp/.codex","sourceLabel":".codex","root":"/tmp/.codex","title":"Plain","cwd":"/tmp","updated":1,"path":"","accountID":"","archived":false,"model":""}],
        "sources":[{"id":"Codex:\(home.path)","provider":"Codex","root":"\(home.path)","label":"Venice AI","count":1,"backend":{"preset":"venice","providerID":"venice","name":"Venice AI","keyAccount":"venice@\(home.path)"}},
        {"id":"Codex:/tmp/.codex","provider":"Codex","root":"/tmp/.codex","label":".codex","count":1}],"errors":[]}
        """
        let imported = try JSONDecoder().decode(ImportResult.self, from: Data(scan.utf8))
        let venice = imported.sessions[0], plain = imported.sessions[1], source = imported.sources[0]
        precondition(venice.provider == "Codex" && venice.displayProvider == "Venice AI" && plain.displayProvider == "Codex")
        precondition(source.label == "Venice AI" && source.backend?.providerName == "Venice AI" && imported.sources[1].backend == nil)
        precondition(venice.backend?.keyAccount == "venice@" + home.path)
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
        precondition(store.banner == "Venice AI needs an API key")
        precondition(store.bannerAction?.message == store.banner && store.bannerAction?.title == "Add key")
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
        precondition(sent[0]["providerKey"] as? String == "test-key-not-real" && sent[0]["providerKeyAccount"] as? String == "venice@" + home.path && sent[0]["teammateRequest"] == nil)
        precondition((sent[0]["session"] as? [String: Any])?["backend"] as? [String: String] == ["preset": "venice", "providerID": "venice", "name": "Venice AI", "keyAccount": "venice@" + home.path])
        precondition(sent[1]["providerKey"] == nil && sent[1]["providerKeyAccount"] == nil && sent[1]["teammateRequest"] == nil, "An ordinary profile never receives a provider key")
        precondition(sent[1]["speed"] as? String == "" && sent[1]["effort"] as? String == "", "An untouched reply overrode the session's speed or effort")
        precondition(sent[2]["teammateRequest"] as? Bool == true && sent[2]["providerKey"] == nil)
        for name in ["models.json", "model-tuning.json", "queued-prompts.json", "session-index.json"] {
            let saved = (try? String(contentsOf: root.appendingPathComponent("state/" + name), encoding: .utf8)) ?? ""
            precondition(!saved.contains("test-key-not-real"), "\(name) holds the provider key")
        }
        // A custom endpoint may run without a key.
        let lab = CampSession(id: "Codex:\(custom.path):t3", sessionID: "t3", provider: "Codex", sourceID: "Codex:\(custom.path)", sourceLabel: "Lab", root: custom.path, title: "Local model", cwd: root.path, updated: 3, path: "", accountID: "", archived: false, backend: ModelProviderBackend(preset: "custom", providerID: "custom-lab", name: "Lab", keyAccount: "custom-lab@\(custom.path)#0123456789ab"))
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
        // Without a key the sheet keeps the message and offers the key form.
        try keys.remove(account: "venice@" + home.path)
        precondition(starter.newSessionMissingKey(source)?.profile == home.path, "The sheet finds a missing key before the first message")
        precondition(!starter.startNewSession(source, cwd: root.path, model: "glm-4.6", prompt: "Again"))
        precondition(starter.newSessionError == "Venice AI needs an API key" && starter.newSessionNeedsKey?.profile == home.path && starter.conversations.isEmpty)
        // Adding the key returns to the sheet with what the user wrote.
        let typed = NewSessionDraft(sourceID: source.id, cwd: root.path, model: "glm-4.6", prompt: "Keep this text", editable: true)
        starter.newSessionSheet = typed
        starter.addKeyForNewSession(typed, missing: starter.newSessionNeedsKey!)
        try await until { starter.sourceSheet }
        precondition(starter.newSessionSheet == nil && starter.sourceTab == "Models" && starter.modelProviders.replacingKey == home.path)
        starter.resumeNewSession(after: try JSONDecoder().decode(ProviderProfile.self, from: Data(profile(home.path, models: ["qwen3-coder"]).utf8)))
        try await until { starter.newSessionSheet != nil }
        precondition(!starter.sourceSheet && starter.newSessionSheet?.prompt == "Keep this text" && starter.newSessionSheet?.editable == true && starter.pendingNewSession == nil)
        // A launch that fails before Codex starts the thread keeps the sheet open with its message.
        try keys.save("test-key-not-real", account: "venice@" + home.path, label: "Capybara Camp · Venice AI")
        let rejecting = CampStore(stateDirectory: root.appendingPathComponent("rejected"), conversationProcess: { fixtureProcess("rejected") })
        rejecting.applyImport(ImportResult(sessions: [], sources: [source], errors: []))
        rejecting.newSession(source.id)
        precondition(rejecting.startNewSession(source, cwd: root.path, model: "", prompt: "Hello"))
        try await until { rejecting.newSessionStarting == nil }
        precondition(rejecting.newSessionError == "Session ownership could not be verified" && rejecting.newSessionSheet != nil && rejecting.sessions.isEmpty && rejecting.conversations.isEmpty)

        testCase("settings flows")
        // The helper ranks candidates; the app keeps its order.
        precondition(ModelProviders.recommended([ProviderModel(id: "a", label: "A"), ProviderModel(id: "b", label: "B", coding: true)]) == ["a", "b"])
        precondition(ModelProviders.recommended((0..<12).map { ProviderModel(id: "m\($0)", label: "M", coding: $0 % 2 == 0) }) == ["m0", "m1", "m2", "m3", "m4", "m5", "m6", "m7"])
        let parsed = try ModelProviders.headers("X-Org: lab\n\n  X-Team : core  ")
        precondition(parsed == ["X-Org": "lab", "X-Team": "core"])
        do { _ = try ModelProviders.headers("no colon"); preconditionFailure("A malformed header was accepted") } catch {}
        let helper = ProviderHelperFixture(), vault = MemoryModelProviderKeys()
        let providers = ModelProviders(keys: vault, call: { try await helper.call($0, $1) })
        var changes = 0
        providers.changed = { changes += 1 }
        // Candidates arrive ranked by the helper, coding models first here.
        let candidates = [6, 7, 8, 9, 10, 1, 2, 3, 4, 5].map { model("m\($0)", coding: $0 > 5) }.joined(separator: ",")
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
        precondition(providers.selectedID == home.path && providers.choosingModels.isEmpty && providers.candidates[home.path]?.count == 10 && !providers.adding)
        precondition(providers.notice == "Venice AI is ready with 8 models" && providers.ready == home.path && providers.showsStatus(for: home.path) && !providers.showsStatus(for: ""),
            "The notice belongs to the new profile's card and offers a first session")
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
        precondition(NSDictionary(dictionary: helper.requests[5].body).isEqual(to: ["profile": home.path, "key": "test-key-not-real", "key_account": "venice@" + home.path, "models": ["m7", "m6"]]))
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
        precondition(NSDictionary(dictionary: helper.requests[9].body).isEqual(to: ["profile": home.path, "key": "next-test-key", "key_account": "venice@" + home.path]))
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

        testCase("edit and endpoint keys")
        // A new URL moves a custom profile to a new Keychain account: the old
        // key goes and a key given with the change is kept under the new one.
        let labProfile = try JSONDecoder().decode(ProviderProfile.self, from: Data(profile(custom.path, preset: "custom", id: "custom-lab", name: "Lab", models: ["my-model"]).utf8))
        try vault.save("old-test-key", account: labProfile.keyAccount, label: "Capybara Camp · Lab")
        await providers.refresh()
        let movedProfile = profile(custom.path, preset: "custom", id: "custom-lab", name: "Lab Two", models: ["my-model"]).replacingOccurrences(of: "\"key_account\":\"custom-lab@\(custom.path)\"", with: "\"key_account\":\"custom-lab@\(custom.path)#abcdef012345\"")
        helper.answer("provider-save", "{\"profile\":\(movedProfile),\"check\":{\"ok\":true,\"code\":\"ok\",\"message\":\"\",\"candidates\":[]}}")
        providers.editing = custom.path
        let edited = await providers.edit(labProfile, name: "Lab Two", baseURL: "https://lab.example/v1", headers: ["X-Org": "lab"], key: "new-test-key")
        precondition(edited && providers.editing.isEmpty && providers.notice == "Saved Lab Two")
        precondition(NSDictionary(dictionary: helper.requests.last!.body).isEqual(to: ["profile": custom.path, "name": "Lab Two", "base_url": "https://lab.example/v1", "headers": ["X-Org": "lab"], "key": "new-test-key", "key_account": labProfile.keyAccount]))
        let movedKey = try vault.read(account: "custom-lab@\(custom.path)#abcdef012345")
        precondition(!vault.contains(account: labProfile.keyAccount) && movedKey == "new-test-key")
        precondition(ModelProviders.home(ofAccount: "custom-lab@\(custom.path)#abcdef012345") == custom.path && ModelProviders.home(ofAccount: "venice@/a#b") == "/a#b" && ModelProviders.home(ofAccount: "nohome") == nil)

        testCase("orphaned keys")
        // Keys whose profile is gone are deleted; a home whose record exists
        // but isn't listed (damaged, or outside a development fixture) keeps its key.
        let gone = root.appendingPathComponent(".codex-openrouter"), kept = root.appendingPathComponent(".codex-huggingface")
        try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: kept.appendingPathComponent("camp-provider.json"))
        try vault.save("x", account: "openrouter@" + gone.path, label: "")
        try vault.save("x", account: "huggingface@" + kept.path, label: "")
        try vault.save("x", account: "custom-lab@" + custom.path + "#000000000000", label: "")
        helper.answer("provider-profiles", "{\"profiles\":[\(movedProfile)]}")
        await providers.refresh()
        precondition(!vault.contains(account: "openrouter@" + gone.path) && vault.contains(account: "huggingface@" + kept.path), "Only keys without a profile go")
        precondition(!vault.contains(account: "custom-lab@" + custom.path + "#000000000000") && vault.contains(account: "custom-lab@\(custom.path)#abcdef012345"), "A listed profile keeps only its current account")

        testCase("damaged profiles")
        // A damaged home is listed with its problem; removing it deletes its
        // key with the other keys left without a profile.
        let damagedJSON = "{\"profile\":\"\(kept.path)\",\"source_id\":\"Codex:\(kept.path)\",\"preset\":\"\",\"name\":\".codex-huggingface\",\"provider_id\":\"\",\"base_url\":\"\",\"headers\":{},\"key_account\":\"\",\"key_required\":false,\"models_updated_at\":\"\",\"default_model\":\"\",\"models\":[],\"problem\":\"This provider profile is damaged. Remove it in Model providers and add it again\"}"
        helper.answer("provider-profiles", "{\"profiles\":[\(damagedJSON),\(movedProfile)]}")
        await providers.refresh()
        let broken = providers.profiles.first { $0.profile == kept.path }!
        precondition(broken.problem?.contains("damaged") == true && vault.contains(account: "huggingface@" + kept.path))
        precondition(ModelProvidersView.removeMessage(broken).contains("Adding this provider again creates a new profile"))
        try FileManager.default.removeItem(at: kept.appendingPathComponent("camp-provider.json"))
        helper.answer("provider-remove", "{\"ok\":true}")
        let removedBroken = await providers.remove(broken)
        precondition(removedBroken && !vault.contains(account: "huggingface@" + kept.path) && vault.contains(account: "custom-lab@\(custom.path)#abcdef012345"))
        precondition(providers.notice == "Removed .codex-huggingface. Its sessions stay in \(abbreviatedHome(kept.path))")
        let venicePreset = ModelProviderPreset.named("venice")!
        precondition(venicePreset.keysURL?.absoluteString == "https://venice.ai/settings/api" && ModelProviderPreset.dashboardErrors.contains("The key was refused. Check it in the provider's dashboard"))
        precondition(ModelProviderPreset.needsCodex("Install Codex 0.163 or later to use model providers") && ModelProviderPreset.needsCodex("Model provider profiles need Codex 0.163 or later. This Mac has Codex 0.162.0"))

        testCase("new session modes")
        // "Can edit this folder" approves the folder before the first turn and
        // keeps that access for the session's next turns.
        try keys.save("test-key-not-real", account: "venice@" + home.path, label: "Capybara Camp · Venice AI")
        let editingRecords = root.appendingPathComponent("editing.json")
        let editor = CampStore(stateDirectory: root.appendingPathComponent("editing"), conversationProcess: { fixtureProcess("new-session", [editingRecords.path]) })
        editor.applyImport(ImportResult(sessions: [], sources: [source], errors: []))
        editor.executionContextReader = { s in ExecutionContext(fingerprint: String(repeating: "b", count: 64), cwd: s.cwd, profile: s.root, provider: s.provider, permissionSummary: "Fixture") }
        precondition(editor.newSessionModels(source.id).isEmpty)
        editor.newSession(source.id)
        precondition(editor.startNewSession(source, cwd: root.path, model: "qwen3-coder", prompt: "Fix the tests", editable: true))
        let editedID = "Codex:\(home.path):22222222-2222-4222-8222-222222222222"
        try await until { editor.selectedID == editedID }
        try await until { editor.conversations.isEmpty }
        let editRequest = try records(editingRecords)[0]
        precondition(editRequest["mode"] as? String == "implementation" && editRequest["executionApproved"] as? Bool == true && editRequest["newSession"] as? Bool == true)
        precondition(editRequest["executionContext"] as? String == String(repeating: "b", count: 64) && editRequest["providerKeyAccount"] as? String == "venice@" + home.path)
        precondition(editRequest["permissions"] as? [String: String] == ["profile": "", "sandbox": "workspace-write", "approval": "on-request", "reviewer": "user", "claudeMode": ""])
        precondition(editor.sessionPermissions.grants[editedID]?.settings == CampStore.newSessionEditPermissions, "The session keeps the folder access it started with")
        // Cancel stops a start before Codex's thread exists and opens nothing.
        let held = root.appendingPathComponent("held.json")
        let cancelling = CampStore(stateDirectory: root.appendingPathComponent("cancelling"), conversationProcess: { fixtureProcess("record-launch", [held.path]) })
        cancelling.applyImport(ImportResult(sessions: [], sources: [source], errors: []))
        cancelling.newSession(source.id)
        precondition(cancelling.startNewSession(source, cwd: root.path, model: "", prompt: "Hello"))
        cancelling.cancelNewSession()
        precondition(cancelling.newSessionSheet == nil && cancelling.newSessionStarting == nil)
        try await until { cancelling.conversations.isEmpty }
        precondition(cancelling.newSessionError.isEmpty && cancelling.banner.isEmpty && cancelling.selectedID == nil, "A cancelled start reports nothing")
        // Busy reasons name what is busy.
        precondition(cancelling.newSessionBusyReason(source) == nil)
        // The saved model list stands in until the next scan brings a catalog.
        let listedStore = CampStore(stateDirectory: root.appendingPathComponent("listed"), conversationProcess: { fixtureProcess("record-launch", [held.path]) })
        listedStore.applyImport(ImportResult(sessions: [], sources: [source], errors: []))
        listedStore.modelProviders.call = { action, _ in
            precondition(action == "provider-profiles")
            return Data("{\"profiles\":[\(profile(home.path, models: ["saved-model"]))]}".utf8)
        }
        await listedStore.modelProviders.refresh()
        precondition(listedStore.newSessionModels(source.id).map(\.id) == ["saved-model"] && listedStore.defaultNewSessionModel(source.id) == "saved-model")
        // Attached sessions never reach a provider turn.
        listedStore.applyImport(imported)
        listedStore.open(venice)
        listedStore.draft = "Use @Plain"
        try listedStore.mentions.set([SessionReference(id: plain.id, title: plain.title, scope: "local", cloud: nil)], for: venice.id)
        listedStore.send()
        precondition(listedStore.banner == ModelProviders.attachedSessionsRefusal && listedStore.conversations.isEmpty)

        precondition(Bridge.activeProcesses.isEmpty)
        print("ModelProvidersTests passed")
    }
}
