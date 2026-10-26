import Foundation

@main struct AutoContinueTests {
    @MainActor static func until(_ condition: () -> Bool, line: Int = #line) async throws {
        for _ in 0..<1500 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        preconditionFailure("Timed out waiting for auto-continue at line \(line)")
    }
    static func source(_ root: URL, label: String, provider: String = "Codex") -> CampSource {
        CampSource(id: provider + ":" + root.path, provider: provider, root: root.path, label: label, count: 1)
    }
    static func account(_ source: CampSource, _ key: String?, auth: String = "chatgpt", at: Double, windows: [UsageWindow] = [],
                        blocked: Bool = false, resetsAt: Double? = nil, allowed: Bool? = true, usageSource: String = "live") -> ProfileUsage {
        ProfileUsage(provider: source.provider, root: source.root, sourceID: source.id, signedIn: auth != "none", auth: auth, accountKey: key,
                     email: key.map { $0.replacingOccurrences(of: ":", with: "-") + "@example.com" }, plan: "pro", usageAllowed: allowed, blocked: blocked,
                     resetsAt: resetsAt, windows: windows, usageSource: usageSource, checkedAt: at)
    }
    static func requests(_ url: URL) -> [[String: Any]] {
        ((try? String(contentsOf: url, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }
    static func root(_ request: [String: Any]) -> String { (request["session"] as? [String: Any])?["root"] as? String ?? "" }

    // Two Codex profiles on different accounts, a session on the first, the
    // fixture provider and a session mover that answers like the helper.
    @MainActor final class Lab {
        let root: URL, control: URL, trace: URL
        let a: CampSource, b: CampSource
        let session: CampSession
        let store: CampStore
        var moves: [SessionMoveRequest] = []
        var recorded = true, output = false
        var bID: String { b.id + ":" + session.sessionID }
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("auto-continue-" + UUID().uuidString)
            control = root.appendingPathComponent("control"); trace = root.appendingPathComponent("requests.jsonl")
            for folder in ["control", "codex-a", "codex-b"] { try FileManager.default.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true) }
            a = AutoContinueTests.source(root.appendingPathComponent("codex-a"), label: ".codex")
            b = AutoContinueTests.source(root.appendingPathComponent("codex-b"), label: ".codex-pipeline")
            session = CampSession(id: a.id + ":thread-1", sessionID: "thread-1", provider: "Codex", sourceID: a.id, sourceLabel: a.label, root: a.root,
                                  title: "Release notes", cwd: root.path, updated: 1, path: "", accountID: "", archived: false)
            let control = control, trace = trace
            store = CampStore(stateDirectory: root.appendingPathComponent("state"), conversationProcess: { fixtureProcess("accounts", [control.path, trace.path]) })
            store.sources = [a, b]; store.sessions = [session]
            let now = Date().timeIntervalSince1970, first = a, second = b
            store.autoContinue.usageReader = { @MainActor _ in [AutoContinueTests.account(first, "codex:one", at: now), AutoContinueTests.account(second, "codex:two", at: now)] }
            store.sessionMover = { @MainActor [weak self] request in
                guard let self else { throw CampError.message("The lab is gone") }
                self.moves.append(request)
                let from = "Codex:" + request.from.root, to = "Codex:" + request.to.root
                return SessionMoveReceipt(moveID: request.moveID, provider: request.from.provider, sessionID: request.from.sessionID,
                    from: .init(id: from + ":" + request.from.sessionID, sourceID: from, root: request.from.root, path: nil),
                    to: .init(id: to + ":" + request.from.sessionID, sourceID: to, root: request.to.root, path: request.to.root + "/sessions/rollout-thread-1.jsonl"),
                    files: [.init(path: "sessions/rollout-thread-1.jsonl", bytes: 10, mode: "cloned")], children: [],
                    attemptRecorded: self.recorded, attemptHadOutput: self.output, strippedItems: request.stripEncrypted ? 2 : 0)
            }
        }
        func limit(_ profile: String, kind: String = "weekly", resetsAt: Double) throws {
            try Data(#"{"kind":"\#(kind)","resetsAt":\#(Int(resetsAt)),"message":"You’ve hit your usage limit.","source":"error"}"#.utf8)
                .write(to: control.appendingPathComponent(profile + ".limit"))
        }
        func clear(_ profile: String) { try? FileManager.default.removeItem(at: control.appendingPathComponent(profile + ".limit")) }
        func hold(_ on: Bool) throws {
            if on { try Data().write(to: control.appendingPathComponent("hold")) } else { try FileManager.default.removeItem(at: control.appendingPathComponent("hold")) }
        }
        // Sends from the open chat, as the composer does.
        func send(_ text: String) {
            store.selectedID = session.id
            store.messages = [Message(id: "history", role: "assistant", text: "Earlier answer")]
            store.draft = text
            store.send()
        }
        var requests: [[String: Any]] { AutoContinueTests.requests(trace) }
        func done() { try? FileManager.default.removeItem(at: root) }
    }

    @MainActor static func main() async throws {
        try await routing()
        try await continuation()
        try await resend()
        try await waiting()
        try await settingOff()
        try await blockedBeforeSending()
        try await encryptedHistory()
        try await busyAccount()
        print("PASS: account routing, session moves, re-keying, retry table, dividers, queue moves, encrypted history retry and the auto-continue setting")
    }

    @MainActor static func routing() async throws {
        testCase("routing")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("auto-continue-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let now = 1_800_000_000.0
        let accounts = AutoContinue(directory: root)
        accounts.clock = { Date(timeIntervalSince1970: now) }
        precondition(accounts.enabled, "Auto-continue starts on")
        let a = source(root.appendingPathComponent(".codex"), label: ".codex"), b = source(root.appendingPathComponent(".codex-pipeline"), label: ".codex-pipeline")
        let c = source(root.appendingPathComponent(".codex-work"), label: ".codex-work"), d = source(root.appendingPathComponent(".codex-api"), label: ".codex-api")
        var provider = source(root.appendingPathComponent("venice"), label: "Venice"); provider.backend = ModelProviderBackend(preset: "venice", providerID: "venice", name: "Venice AI", keyAccount: "venice")
        let claude = source(root.appendingPathComponent(".claude"), label: ".claude", provider: "Claude")
        let all = [a, b, c, d, provider, claude]
        precondition(accounts.ordered("Codex", all).map(\.id) == [a, d, b, c].map(\.id), "Model provider profiles take part")
        precondition(accounts.ordered("Claude", all).map(\.id) == [claude.id])
        // Nothing checked yet: every other profile is a candidate, in order.
        precondition(accounts.target(from: a, sources: all, busy: { _ in false })?.id == d.id)
        accounts.usageReader = { @MainActor _ in [account(a, "codex:one", at: now), account(b, "codex:one", at: now), account(c, "codex:two", at: now), account(d, nil, auth: "apiKey", at: now)] }
        await accounts.refresh(all)
        precondition(accounts.checkedAt != nil && !accounts.stale && accounts.error.isEmpty)
        accounts.record(UsageLimit(provider: "Codex", kind: "weekly", resetsAt: now + 3600, message: "", source: "error"), sourceID: a.id)
        precondition(accounts.block(a.id, sources: all) == AccountBlock(kind: "weekly", resetsAt: now + 3600))
        precondition(accounts.block(b.id, sources: all) == AccountBlock(kind: "weekly", resetsAt: now + 3600), "A profile on the limited account was free")
        precondition(!accounts.participates(d) && !accounts.participates(provider), "An API key or a model provider took part")
        // Same account and API keys are skipped; a busy profile still takes the queue.
        precondition(accounts.target(from: a, sources: all, busy: { _ in false })?.id == c.id)
        precondition(accounts.target(from: a, sources: all, busy: { $0.id == c.id })?.id == c.id)
        let e = source(root.appendingPathComponent(".codex-e"), label: ".codex-e")
        let more = all + [e]
        accounts.usageReader = { @MainActor _ in [account(e, "codex:three", at: now)] }
        await accounts.refresh([e])
        precondition(accounts.target(from: a, sources: more, busy: { $0.id == c.id })?.id == e.id, "A free account lost to a busy one")
        accounts.reorder(e.id, to: 0, provider: "Codex", sources: more)
        precondition(accounts.ordered("Codex", more).first?.id == e.id && accounts.target(from: a, sources: more, busy: { _ in false })?.id == e.id)
        accounts.setIncluded(e.id, false)
        precondition(!accounts.included(e.id) && accounts.target(from: a, sources: more, busy: { _ in false })?.id == c.id, "A left-out profile was used")
        // Every account at its limit: nothing to continue on, and the first reset is known.
        accounts.record(UsageLimit(provider: "Codex", kind: "session", resetsAt: now + 600, message: "", source: "error"), sourceID: c.id)
        precondition(accounts.target(from: a, sources: more, busy: { _ in false }) == nil && !accounts.anyFree("Codex", sources: more))
        precondition(accounts.firstReset("Codex", sources: more) == now + 600)
        precondition(accounts.waitingText("Codex", reset: now + 600) == "Every Codex account is at its limit. The first one resets at " + AutoContinue.resetText(now + 600, now: Date(timeIntervalSince1970: now)))
        precondition(accounts.waitingText("Claude", reset: nil) == "Every Claude account is at its limit")
        accounts.clock = { Date(timeIntervalSince1970: now + 601) }
        precondition(accounts.block(c.id, sources: more) == nil && accounts.anyFree("Codex", sources: more) && accounts.target(from: a, sources: more, busy: { _ in false })?.id == c.id, "A reset didn't free the account")
        // The newest evidence wins: a live meter at 100% blocks, a later check clears it.
        accounts.record(UsageMeter(windows: [UsageWindow(kind: "weekly", usedPercent: 100, windowMinutes: 10080, resetsAt: now + 9000)], blocked: true), sourceID: c.id)
        precondition(accounts.block(c.id, sources: more) == AccountBlock(kind: "weekly", resetsAt: now + 9000))
        accounts.usageReader = { @MainActor _ in [account(c, "codex:two", at: now + 700, windows: [UsageWindow(kind: "weekly", usedPercent: 40, windowMinutes: 10080, resetsAt: now + 9000)])] }
        await accounts.refresh([c])
        precondition(accounts.block(c.id, sources: more) == nil, "A newer usage check didn't clear the meter")
        accounts.usageReader = { @MainActor _ in [account(c, "codex:two", at: now + 800, allowed: false)] }
        await accounts.refresh([c])
        precondition(accounts.block(c.id, sources: more) != nil, "ordinaryUsageAllowed false must block")
        precondition(AutoContinue.block([UsageWindow(kind: "model", usedPercent: 120, name: "GPT-5.5 Pro")], blocked: false, resetsAt: nil) == nil, "One model's bucket blocked the account")
        // A Claude check with nothing to report doesn't undo a limit Camp saw.
        accounts.record(UsageLimit(provider: "Claude", kind: "session", resetsAt: now + 5000, message: "", source: "result"), sourceID: claude.id)
        accounts.usageReader = { @MainActor _ in [account(claude, "claude:org:one", auth: "claude.ai", at: now + 900, allowed: nil, usageSource: "none")] }
        await accounts.refresh([claude])
        precondition(accounts.block(claude.id, sources: all) != nil)
        // Settings and limits survive a relaunch, privately.
        let reopened = AutoContinue(directory: root)
        precondition(reopened.saved == accounts.saved && reopened.ordered("Codex", more).first?.id == e.id && !reopened.included(e.id))
        let mode = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("auto-continue.json").path)[.posixPermissions] as? Int
        precondition(mode == 0o600)
        // The divider names the limit, the old profile, its reset and the new profile.
        let move = SessionMove(id: "m", from: "a", to: "b", provider: "Codex", sessionID: "s", fromRoot: "/a", toRoot: "/b", fromLabel: ".codex", toLabel: ".codex-pipeline",
                               toSourceID: "Codex:/b", kind: "weekly", resetsAt: now + 3 * 86400, created: now)
        precondition(AutoContinue.dividerText(move) == "Weekly limit on .codex until " + AutoContinue.resetText(now + 3 * 86400, now: Date(timeIntervalSince1970: now)) + ". Continued on .codex-pipeline")
        precondition(AutoContinue.resetText(now + 60, now: Date(timeIntervalSince1970: now)) == Date(timeIntervalSince1970: now + 60).formatted(date: .omitted, time: .shortened), "A reset today must read as a time")
        var credits = move; credits.kind = "credits"; credits.resetsAt = nil
        precondition(AutoContinue.dividerText(credits) == "Credit limit on .codex. Continued on .codex-pipeline")
        precondition(CampStore.refusedEncryptedHistory("unexpected status 400 Bad Request: The encrypted content could not be verified.") &&
                     CampStore.refusedEncryptedHistory("messages.1.content.0: Invalid `signature` in `thinking` block") &&
                     !CampStore.refusedEncryptedHistory("You’ve hit your usage limit."))
        // The retry table: the original again with its id, or a short continuation.
        let item = QueuedPrompt(id: "q", sessionID: "s", text: "Write the notes", model: "gpt", effort: "high", speed: "", state: "moving", permissionRevision: "r", attemptID: "9b2f3c4d-0000-4000-8000-000000000001")
        let resend = CampStore.continuation(of: item, recorded: false, output: false)
        precondition(resend.id == "q" && resend.text == "Write the notes" && resend.attemptID == item.attemptID && resend.state == "waiting")
        let answer = CampStore.continuation(of: item, recorded: true, output: false), going = CampStore.continuation(of: item, recorded: true, output: true)
        precondition(answer.text == "Answer my last message" && going.text == "Continue where you stopped")
        for next in [answer, going] {
            precondition(next.id != item.id && next.attemptID != item.attemptID && UUID(uuidString: next.attemptID ?? "")?.uuidString.lowercased() == next.attemptID)
            precondition(next.model == "gpt" && next.effort == "high" && next.permissionRevision == "r" && next.state == "waiting" && next.sessionID == "s")
        }
        // Account rows: plain labels, no raw states.
        precondition(AutoContinueAccountsView.identity(nil) == "Not checked yet")
        precondition(AutoContinueAccountsView.identity(account(a, "codex:one", at: now)) == "codex-one@example.com · Pro")
        precondition(AutoContinueAccountsView.identity(account(d, nil, auth: "apiKey", at: now)) == "Uses an API key · Doesn't take part")
        precondition(AutoContinueAccountsView.identity(account(d, nil, auth: "none", at: now)) == "Signed out")
        precondition(AutoContinueAccountsView.windowName(UsageWindow(kind: "session", usedPercent: 1)) == "Session" && AutoContinueAccountsView.blockText(AccountBlock(kind: "weekly", resetsAt: nil), now: Date()) == "At its limit")
    }
    @MainActor static func continuation() async throws {
        testCase("continue on the next account", seconds: 60)
        let lab = try Lab(); defer { lab.done() }
        let store = lab.store, old = lab.session.id
        let reset = Date().timeIntervalSince1970 + 3 * 86400
        try lab.limit("codex-a", resetsAt: reset)
        try lab.hold(true)
        store.move(old, .done)
        store.rememberModel("gpt-fixture", for: old)
        store.modelTuning[old] = ["gpt-fixture": ModelTuning(effort: "high", speed: "")]; store.saveModelTuning()
        let grant = SessionPermissionGrant(settings: PermissionSettings(sandbox: "workspace-write", approval: "on-request"),
            context: ExecutionContext(fingerprint: String(repeating: "a", count: 64), cwd: lab.root.path, profile: lab.a.root, provider: "Codex", permissionSummary: ""))
        try store.sessionPermissions.save(grant, for: old)
        let bRoot = lab.b.root
        store.executionContextReader = { s in ExecutionContext(fingerprint: String(repeating: s.root == bRoot ? "b" : "a", count: 64), cwd: s.cwd, profile: s.root, provider: s.provider, permissionSummary: "") }
        store.notifications.record(key: "earlier-turn", sessionID: old, title: "Release notes", kind: "finished")
        store.queuedPrompts.append(QueuedPrompt(id: "later", sessionID: old, text: "Then tag the release", model: "gpt-fixture", effort: "high", speed: "", permissionRevision: grant.revision))
        store.saveQueue()
        lab.send("Write the release notes")
        precondition(store.draft.isEmpty)
        try store.mentions.set([SessionReference(id: "notes", title: "Notes")], for: old)
        try await until { store.autoContinue.moves.first?.phase == "committed" && store.conversations[lab.bID]?.accepted == true }
        let move = store.autoContinue.moves[0], first = lab.requests[0], second = lab.requests[1]
        precondition(store.autoContinue.moves.count == 1 && move.from == old && move.to == lab.bID && move.kind == "weekly" && move.resetsAt == Double(Int(reset)))
        precondition(lab.moves.count == 1 && lab.moves[0].from.root == lab.a.root && lab.moves[0].to.root == lab.b.root && !lab.moves[0].stripEncrypted)
        precondition(lab.moves[0].attemptID == first["attemptID"] as? String && move.attemptID == lab.moves[0].attemptID, "The move looked for another attempt")
        // The card keeps its place under its new key and never asks for attention.
        precondition(store.visibleSessions.map(\.id) == [lab.bID], "The superseded copy is still on the board")
        precondition(store.stage(store.sessions.first { $0.id == lab.bID }!) == .progress && store.stages[lab.bID] == .done && store.stages[old] == nil)
        precondition(store.modelChoices[lab.bID] == "gpt-fixture" && store.modelChoices[old] == nil && store.modelTuning[lab.bID]?["gpt-fixture"]?.effort == "high" && store.modelTuning[old] == nil)
        precondition(store.mentions.references(for: lab.bID).map(\.id) == ["notes"] && store.mentions.references(for: old).isEmpty)
        let moved = store.sessionPermissions.grants[lab.bID]
        precondition(moved?.revision == grant.revision && moved?.context.fingerprint == String(repeating: "b", count: 64) && store.sessionPermissions.grants[old] == nil, "Permissions didn't follow with their revision")
        precondition(!store.notifications.entries.contains { $0.sessionID == old })
        let info = store.notifications.entries.first { $0.kind == "info" }
        precondition(info?.sessionID == lab.bID && info?.summary == "Continued on .codex-pipeline" && info?.detail == AutoContinue.dividerText(move))
        precondition(!store.notifications.entries.contains { $0.kind == "attention" }, "A successful move asked for attention")
        // The continuation goes first, then the rest of the queue, on the new account.
        precondition(store.queuedPrompts.map(\.sessionID) == [lab.bID, lab.bID] && store.queuedPrompts.last?.id == "later")
        precondition(root(first) == lab.a.root && first["prompt"] as? String == "Write the release notes")
        precondition(root(second) == lab.b.root && second["prompt"] as? String == "Answer my last message" && second["attemptID"] as? String == move.continuationID)
        precondition(move.continuationID != first["attemptID"] as? String && second["model"] as? String == "gpt-fixture" && second["effort"] as? String == "high")
        precondition(second["mode"] as? String == "implementation" && second["executionContext"] as? String == String(repeating: "b", count: 64))
        // The open chat followed the session and draws one divider before the continuation.
        precondition(store.selectedID == lab.bID && store.messages.map(\.text).prefix(2) == ["Earlier answer", "Write the release notes"])
        let dividers = store.moveDividers(store.selected!)
        precondition(dividers.anchored == [move.continuationID!: AutoContinue.dividerText(move)] && dividers.trailing.isEmpty)
        precondition(store.messages.contains { $0.id == move.continuationID && $0.text == "Answer my last message" })
        try lab.hold(false)
        try await until { store.conversations.isEmpty && store.queuedPrompts.isEmpty }
        precondition(lab.requests.count == 3 && root(lab.requests[2]) == lab.b.root && lab.requests[2]["prompt"] as? String == "Then tag the release", "The queue didn't follow the session")
        let saved = try JSONDecoder().decode([String: [SessionMove]].self, from: Data(contentsOf: lab.root.appendingPathComponent("state/session-moves.json")).replacingVersion())
        precondition(saved["moves"]?.first?.phase == "committed")
        let movesMode = try FileManager.default.attributesOfItem(atPath: lab.root.appendingPathComponent("state/session-moves.json").path)[.posixPermissions] as? Int
        precondition(movesMode == 0o600)
        // Re-keying and committing again change nothing.
        let before = (store.stages, store.modelChoices, store.sessionPermissions.grants, store.queuedPrompts.map(\.id), store.sessions.map(\.id), store.notifications.entries.count)
        store.rekeySession(from: old, to: lab.bID, grant: moved)
        store.commitMove(store.autoContinue.moves[0], grant: moved, path: "", resume: false)
        let after = (store.stages, store.modelChoices, store.sessionPermissions.grants, store.queuedPrompts.map(\.id), store.sessions.map(\.id), store.notifications.entries.count)
        precondition(before == after, "Re-keying a second time changed Camp's records")
        // A relaunch keeps the old copy hidden and reads the info notice back.
        let relaunched = CampStore(stateDirectory: lab.root.appendingPathComponent("state"))
        relaunched.sessions = store.sessions
        precondition(relaunched.visibleSessions.map(\.id) == [lab.bID] && relaunched.stages[lab.bID] != nil)
        let notices = CampNotifications(directory: lab.root.appendingPathComponent("state"))
        precondition(notices.error.isEmpty && notices.entries.contains { $0.kind == "info" && $0.sessionID == lab.bID })
    }

    @MainActor static func resend() async throws {
        testCase("resend when the prompt never arrived", seconds: 60)
        let lab = try Lab(); defer { lab.done() }
        lab.recorded = false
        try lab.limit("codex-a", kind: "session", resetsAt: Date().timeIntervalSince1970 + 3600)
        lab.send("Fix the flaky test")
        try await until { lab.requests.count == 2 && lab.store.conversations.isEmpty }
        let first = lab.requests[0], second = lab.requests[1], move = lab.store.autoContinue.moves[0]
        precondition(root(second) == lab.b.root && second["prompt"] as? String == "Fix the flaky test" && second["attemptID"] as? String == first["attemptID"] as? String, "The original prompt must go again with its id")
        precondition(move.continuationID == first["attemptID"] as? String && !move.recorded)
        let ids = lab.store.messages.map(\.id)
        precondition(Set(ids).count == ids.count && lab.store.messages.filter { $0.text == "Fix the flaky test" }.count == 1, "The resent prompt shows twice")
        precondition(lab.store.moveDividers(lab.store.selected!).anchored[move.continuationID!] != nil)
    }

    @MainActor static func waiting() async throws {
        testCase("every account at its limit", seconds: 60)
        let lab = try Lab(); defer { lab.done() }
        let store = lab.store, now = Date().timeIntervalSince1970
        let soon = now + 1800, later = now + 7200
        try lab.limit("codex-a", kind: "session", resetsAt: soon)
        store.autoContinue.record(UsageLimit(provider: "Codex", kind: "weekly", resetsAt: later, message: "", source: "error"), sourceID: lab.b.id)
        lab.send("Draft the summary")
        try await until { store.autoContinue.waiting[lab.session.id] != nil && store.conversations.isEmpty && store.movingSessions.isEmpty }
        let message = store.autoContinue.waitingText("Codex", reset: soon)
        precondition(lab.moves.isEmpty, "Camp moved to a blocked account")
        precondition(store.stage(lab.session) == .attention && store.banner == message && store.accountWait(lab.session) == message)
        precondition(message.hasPrefix("Every Codex account is at its limit. The first one resets at ") && !message.hasSuffix("."))
        precondition(store.queued(lab.session).map(\.text) == ["Answer my last message"] && store.queued(lab.session)[0].state == "waiting" && store.queuePaused)
        precondition(store.notifications.entries.contains { $0.kind == "attention" && $0.sessionID == lab.session.id })
        // Nothing resumes before a reset; once the first one passes the queue runs by itself.
        store.resumeAfterReset()
        precondition(store.conversations.isEmpty && store.autoContinue.waiting[lab.session.id] != nil)
        lab.clear("codex-a")
        store.autoContinue.clock = { Date(timeIntervalSince1970: soon + 5) }
        store.resumeAfterReset()
        try await until { lab.requests.count == 2 && store.conversations.isEmpty && store.queuedPrompts.isEmpty }
        precondition(root(lab.requests[1]) == lab.a.root && lab.requests[1]["prompt"] as? String == "Answer my last message" && store.autoContinue.waiting.isEmpty && lab.moves.isEmpty)
    }

    @MainActor static func settingOff() async throws {
        testCase("setting off keeps the old behaviour", seconds: 60)
        let lab = try Lab(); defer { lab.done() }
        let store = lab.store
        store.autoContinue.setEnabled(false)
        try lab.limit("codex-a", resetsAt: Date().timeIntervalSince1970 + 3600)
        lab.send("Write the notes")
        try await until { lab.requests.count == 1 && store.conversations.isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        precondition(lab.moves.isEmpty && store.autoContinue.moves.isEmpty && store.queuedPrompts.isEmpty)
        precondition(store.stage(lab.session) == .attention && store.visibleSessions.map(\.id) == [lab.session.id] && store.queuePaused)
        precondition(store.notifications.entries.contains { $0.kind == "attention" && $0.sessionID == lab.session.id })
        precondition(store.autoContinue.ownBlock(lab.a.id)?.kind == "weekly", "The limit should still mark the account")
        precondition(!store.notifications.entries.contains { $0.kind == "info" })
    }

    @MainActor static func blockedBeforeSending() async throws {
        testCase("blocked before sending", seconds: 60)
        let lab = try Lab(); defer { lab.done() }
        lab.recorded = false
        lab.store.autoContinue.record(UsageLimit(provider: "Codex", kind: "session", resetsAt: Date().timeIntervalSince1970 + 3600, message: "", source: "error"), sourceID: lab.a.id)
        lab.send("Check the tests")
        precondition(lab.store.draft.isEmpty && lab.store.isBusy(lab.session), "The card left In progress while moving")
        try await until { lab.store.autoContinue.moves.first?.phase == "committed" && lab.store.conversations.isEmpty && lab.store.queuedPrompts.isEmpty }
        let move = lab.store.autoContinue.moves[0]
        precondition(lab.requests.count == 1 && root(lab.requests[0]) == lab.b.root && lab.requests[0]["prompt"] as? String == "Check the tests", "A blocked profile was tried first")
        precondition(lab.requests[0]["attemptID"] as? String == move.attemptID && move.continuationID == move.attemptID)
    }

    @MainActor static func encryptedHistory() async throws {
        testCase("encrypted history refused once", seconds: 60)
        let lab = try Lab(); defer { lab.done() }
        try lab.limit("codex-a", resetsAt: Date().timeIntervalSince1970 + 3600)
        try Data().write(to: lab.control.appendingPathComponent("codex-b.refuse"))
        lab.send("Summarise the review")
        try await until { lab.moves.count == 2 && lab.requests.count == 3 && lab.store.conversations.isEmpty }
        precondition(lab.moves[1].stripEncrypted && lab.moves[1].moveID == lab.moves[0].moveID && lab.moves[1].attemptID == lab.moves[0].attemptID)
        precondition(lab.requests[1]["attemptID"] as? String == lab.requests[2]["attemptID"] as? String && lab.requests[2]["prompt"] as? String == "Answer my last message")
        precondition(lab.store.autoContinue.moves[0].stripped && lab.store.queuedPrompts.isEmpty)
        precondition(!lab.store.notifications.entries.contains { $0.kind == "attention" }, "The refused history asked for attention")
    }

    @MainActor static func busyAccount() async throws {
        testCase("queue on a busy account", seconds: 60)
        let lab = try Lab(); defer { lab.done() }
        let store = lab.store
        let other = CampSession(id: lab.b.id + ":other", sessionID: "other", provider: "Codex", sourceID: lab.b.id, sourceLabel: lab.b.label, root: lab.b.root,
                                title: "Other work", cwd: lab.root.path, updated: 2, path: "", accountID: "", archived: false)
        store.sessions.append(other)
        try lab.hold(true)
        precondition(store.start(other, prompt: "Busy work", model: "", tuning: ModelTuning()))
        try await until { store.conversations[other.id]?.accepted == true }
        try lab.limit("codex-a", resetsAt: Date().timeIntervalSince1970 + 3600)
        lab.send("Write the notes")
        try await until { store.autoContinue.moves.first?.phase == "committed" }
        precondition(store.parkedQueues.contains(lab.bID) && store.conversations[lab.bID] == nil && store.queued(store.selected!).first?.text == "Answer my last message")
        let move = store.autoContinue.moves[0]
        precondition(store.moveDividers(store.selected!).trailing == [AutoContinue.dividerText(move)], "A waiting continuation needs its divider")
        try lab.hold(false)
        try await until { store.conversations.isEmpty && store.queuedPrompts.isEmpty }
        precondition(lab.requests.map { $0["prompt"] as? String ?? "" } == ["Busy work", "Write the notes", "Answer my last message"] && root(lab.requests[2]) == lab.b.root)
        precondition(store.parkedQueues.isEmpty)
    }
}

private extension Data {
    // session-moves.json carries a version beside the moves.
    func replacingVersion() throws -> Data {
        var value = try JSONSerialization.jsonObject(with: self) as! [String: Any]
        precondition(value.removeValue(forKey: "version") as? Int == 1)
        return try JSONSerialization.data(withJSONObject: value)
    }
}
