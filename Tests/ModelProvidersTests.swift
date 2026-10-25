import Foundation

@main struct ModelProvidersTests {
    @MainActor static func until(_ condition: () -> Bool, line: Int = #line) async throws {
        for _ in 0..<1000 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        preconditionFailure("Timed out waiting at line \(line)")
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

        precondition(Bridge.activeProcesses.isEmpty)
        print("ModelProvidersTests passed")
    }
}
