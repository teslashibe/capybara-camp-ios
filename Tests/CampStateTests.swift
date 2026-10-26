import Foundation

private struct NoPromotionWork: CampPublishingTransport {
    func perform(_ operation: CampPublication) async throws -> Data { preconditionFailure("A saved board link started network work") }
}

@main struct CampStateTests {
    // WCAG 2 contrast ratio between two sRGB hex colours.
    static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        func linear(_ hex: UInt32, _ shift: UInt32) -> Double {
            let value = Double((hex >> shift) & 255) / 255
            return value <= 0.03928 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        func luminance(_ hex: UInt32) -> Double {
            let red: Double = 0.2126 * linear(hex, 16)
            let green: Double = 0.7152 * linear(hex, 8)
            let blue: Double = 0.0722 * linear(hex, 0)
            return red + green + blue
        }
        let (x, y) = (luminance(a), luminance(b))
        return (max(x, y) + 0.05) / (min(x, y) + 0.05)
    }
    static func blend(_ top: UInt32, _ opacity: Double, over base: UInt32) -> UInt32 {
        var result: UInt32 = 0
        for shift: UInt32 in [16, 8, 0] {
            let upper: Double = Double((top >> shift) & 255) * opacity
            let lower: Double = Double((base >> shift) & 255) * (1 - opacity)
            result |= UInt32((upper + lower).rounded()) << shift
        }
        return result
    }
    @MainActor static func main() async throws {
        // Muted and warning text must stay readable on every surface they sit on,
        // including the green-tinted selected rows in the sidebar.
        let surfaces: [UInt32] = [CampPalette.cream, 0xFFFFFF, CampPalette.sidebar, 0xF5E7D4, 0xE4E3DE, 0xDFE5D8,
            blend(CampPalette.green, 0.10, over: CampPalette.sidebar), blend(CampPalette.green, 0.10, over: CampPalette.cream)]
        for text in [CampPalette.muted, CampPalette.warning] {
            for surface in surfaces { precondition(contrast(text, surface) >= 4.5, String(format: "%06X on %06X is %.2f:1", text, surface, contrast(text, surface))) }
        }
        do { _ = try Bridge.process("unsupported-fixture-action"); preconditionFailure("Unsupported helper action accepted") }
        catch { precondition(error.localizedDescription.contains("Unsupported local session action")) }
        // Test executables have no app bundle. Missing bundled helpers must
        // fail explicitly without probing for an alternate language runtime.
        do { _ = try Bridge.process("conversation"); preconditionFailure("Missing bundled helper accepted") }
        catch { precondition(error.localizedDescription.contains("bundled Go session helper is missing")) }
        // Raw states never reach the screen as codes.
        precondition(campStateLabel("unknown") == "Status unavailable" && campStateLabel("needs_review") == "Needs review")
        precondition(campStateLabel("claimed") == "Starting" && campStateLabel("completed") == "Completed" && campStateLabel("new_provider-state") == "New provider state")
        // One state reads the same in Camp queues, planning panes and planner tiles.
        for state in ["claimed", "pending", "started", "cancel_requested", "outcome_unknown", "needs_review", "pending_approval"] {
            precondition(planningStateLabel(state) == campStateLabel(state), "\(state) has two names")
        }
        precondition(planningStateLabel("unknown") == campStateLabel("outcome_unknown") && PlanningParticipant.progress([("draft", "unknown")], planState: "needs_review") == planningStateLabel("unknown"))
        precondition(CloudRequestQueueView.stateLabel("outcome_unknown", cloud: true).hasPrefix(campStateLabel("outcome_unknown") + " · "))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CampStore(stateDirectory: root)
        let a = CampSession(id: "codex-a", sessionID: "a", provider: "Codex", sourceID: "source-a", sourceLabel: "Personal", root: "/tmp", title: "Fix search", cwd: "/tmp/Apple", updated: 1, path: "", accountID: "", archived: false)
        let b = CampSession(id: "claude-b", sessionID: "b", provider: "Claude", sourceID: "source-b", sourceLabel: "Work", root: "/tmp", title: "Write tests", cwd: "/tmp/Banana", updated: 2, path: "", accountID: "", archived: true)
        store.sessions = [a,b]
        precondition(store.sessionCount("all") == 2 && store.sessionCount("Codex") == 1 && store.sessionCount("Claude") == 1)
        // Saved indexes from before model providers decode without a backend.
        let legacy = try JSONDecoder().decode(CampSession.self, from: Data(#"{"id":"x","sessionID":"x","provider":"Codex","sourceID":"s","sourceLabel":".codex","root":"/tmp","title":"t","cwd":"/tmp","updated":1,"path":"","accountID":"","archived":false,"model":""}"#.utf8))
        precondition(legacy.backend == nil && legacy.displayProvider == "Codex")
        precondition(store.filtered.count == 2)
        store.sourceFilter = "Claude"
        precondition(store.filtered.map(\.id) == [b.id])
        store.sourceFilter = "source-a"
        precondition(store.filtered.map(\.id) == [a.id])
        store.sourceFilter = "all"; store.search = "APPLE"
        precondition(store.filtered.map(\.id) == [a.id])
        // Sidebar filters show the board they narrow; Clear filters resets every one.
        store.view = "Chat"; store.showBoard(project: "inbox")
        precondition(store.view == "Board" && store.projectFilter == "inbox" && store.filtersActive)
        store.clearFilters()
        precondition(!store.filtersActive && store.search.isEmpty && store.projectFilter == "all" && store.filtered.count == 2)
        store.search = "APPLE"
        let projects = (1...5).map { CampProject(id: "p\($0)", name: "Project \($0)") } + [CampProject(id: "old", name: "Old", archived: true)]
        precondition(ProjectSidebar.shown(projects, prefix: "local:", selected: "all", all: false).map(\.id) == ["p1", "p2", "p3"])
        precondition(ProjectSidebar.shown(projects, prefix: "local:", selected: "all", all: true).map(\.id) == ["p1", "p2", "p3", "p4", "p5"])
        precondition(ProjectSidebar.shown(projects, prefix: "local:", selected: "local:p5", all: false).map(\.id) == ["p1", "p2", "p3", "p5"])
        store.search = "work"
        precondition(store.filtered.map(\.id) == [b.id])
        precondition(store.stage(a) == .ready && store.stage(b) == .done)
        store.search = ""
        precondition(store.boardSessions(.ready).map(\.id) == [a.id])
        precondition(store.boardSessions(.done).map(\.id) == [b.id])
        store.move(a.id, .done)
        let restored = CampStore(stateDirectory: root)
        precondition(restored.stages[a.id] == .done)
        precondition(store.boardSessions(.ready).isEmpty && store.boardSessions(.done).count == 2)
        let attributes = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("board.json").path)
        precondition(attributes[.posixPermissions] as? Int == 0o600)
        store.move("untrusted-drop", .attention)
        precondition(store.stages["untrusted-drop"] == nil)
        precondition(Stage.manual == [.ready, .done] && store.canMoveStage(a))
        // One action list backs a session card's ··· menu and its right-click menu.
        precondition(store.sessionCardActions(a) == [.open, .stages, .project, .permissions, .share])
        // Subagents shows on a card, and in its menus, only once it has some,
        // and opens the chat on the subagent list.
        let cards = CampStore(stateDirectory: root.appendingPathComponent("cards"))
        cards.sessions = [a, b]
        precondition(cards.subagentCount(a) == 0)
        let helper = ChildSession(id: "helper", sessionID: "h", name: "Explorer", phase: "", workflow: "", status: "running", model: "", path: "", updated: 1)
        cards.applyActivity(ActivityResult(activity: [LiveState(id: a.id, sourceID: a.sourceID, state: "running", model: "", children: [helper], owner: "Codex", pid: 1)], sessions: [], models: [:], errors: [:]))
        precondition(cards.subagentCount(a) == 1 && cards.sessionCardActions(a) == [.open, .subagents, .stages, .project, .permissions, .share])
        cards.loadChildren(a)
        cards.applyActivity(ActivityResult(activity: [], sessions: [], models: [:], errors: [:]))
        precondition(cards.subagentCount(a) == 1, "A finished session keeps the count its list last showed")
        cards.openSubagents(a)
        precondition(cards.selectedID == a.id && cards.view == "Chat" && cards.revealSubagents)
        cards.open(b)
        precondition(!cards.revealSubagents, "Opening a card must not open its subagent list")
        // A column takes a dropped card exactly when the card's menus offer that move.
        let drops = CampStore(stateDirectory: root.appendingPathComponent("drops"))
        drops.sessions = [a, b]
        let planCard = CampSession(id: "plan:fixture", sessionID: "fixture", provider: "Planning", sourceID: "planning", sourceLabel: "Plan", root: "", title: "Plan", cwd: "/tmp", updated: 1, path: "", accountID: "", archived: false)
        let campPlan = CampSession(id: "camp-plan:fixture", sessionID: "fixture", provider: "Planning", sourceID: "camp", sourceLabel: "Camp", root: "", title: "Camp plan", cwd: "", updated: 1, path: "", accountID: "", archived: false)
        func menuMatchesDrops(_ session: CampSession) -> Bool {
            Stage.allCases.allSatisfy { stage in
                (drops.stageMoveBlock(session, to: stage) == nil) == StageMoveItems.options(drops, session).contains { $0.stage == stage && $0.enabled }
            }
        }
        precondition(drops.stageMoveBlock(a, to: .ready) == .current && drops.stageMoveBlock(a, to: .done) == nil && drops.stageMoveBlock(b, to: .ready) == nil)
        precondition(drops.stageMoveBlock(a, to: .progress) == .automatic && drops.stageMoveBlock(a, to: .attention) == .automatic)
        precondition(drops.stageMoveBlock(planCard, to: .done) == .planning && drops.stageMoveBlock(campPlan, to: .done) == .planning && !drops.canChooseStage(campPlan))
        precondition([a, b, planCard, campPlan].allSatisfy(menuMatchesDrops), "Dropping and the stage menu disagree")
        precondition(!drops.dropCard("Fix search", on: .done) && !drops.dropCard(CampStore.cardDragPrefix + "missing", on: .done), "Text from elsewhere moved a card")
        precondition(!drops.dropCard(CampStore.cardDragPrefix + a.id, on: .attention) && drops.stage(a) == .ready)
        drops.draggedCard = a
        precondition(drops.dropCard(CampStore.cardDragPrefix + a.id, on: .done) && drops.stage(a) == .done && drops.draggedCard == nil)
        precondition(CampStore(stateDirectory: root.appendingPathComponent("drops")).stages[a.id] == .done, "A dropped card's column was not saved")
        drops.conversations[a.id] = LocalConversation(session: a, history: [], prompt: "fixture")
        precondition(drops.stageMoveBlock(a, to: .ready) == .running && menuMatchesDrops(a) && !StageMoveItems.options(drops, a).contains { $0.enabled })
        precondition(!drops.dropCard(CampStore.cardDragPrefix + a.id, on: .ready) && drops.stages[a.id] == .done, "A running turn's card moved")
        precondition(drops.banner == StageMoveBlock.running.reason && drops.bannerTone == .info, "A refused drop must say why")
        store.conversations[a.id] = LocalConversation(session: a, history: [], prompt: "fixture")
        precondition(!store.canMoveStage(a), "A running turn owns its card's column")
        precondition(store.sessionCount("active") == 1)
        precondition(store.stage(a) == .progress)
        store.move(a.id, .ready)
        precondition(store.stages[a.id] == .done)
        store.conversations.removeValue(forKey: a.id)
        let external = LiveState(id: b.id, sourceID: b.sourceID, state: "running", model: "opus", children: [], owner: "Claude Code", pid: 123)
        store.applyActivity(ActivityResult(activity: [external], sessions: [], models: [:], errors: [:]))
        precondition(store.stage(b) == .progress)
        var actual = external; actual.effort = "max"; actual.speed = "fast"
        store.selectModel(b, "next-model")
        store.modelTuning[b.id] = ["next-model": ModelTuning(effort: "low", speed: "standard")]
        store.applyActivity(ActivityResult(activity: [actual], sessions: [], models: [:], errors: [:]))
        precondition(store.reportedSettings(b) == ReportedModelSettings(model: "opus", effort: "max", speed: "fast"))
        precondition(store.tuning(b).effort == "low", "Observing a run must not overwrite the next reply's settings")
        let reportedMenu = ModelSettingsMenu(provider: "Claude", title: b.title, sessionModel: b.model, modelLabel: "next-model", models: [], caps: ModelOption(id: "next-model", label: "Next"), choice: store.tuning(b), locked: false, reported: store.reportedSettings(b), selectModel: { _ in }, tune: { _, _ in })
        precondition(reportedMenu.displayedModel == "opus" && reportedMenu.effortTitle == "Max")
        // Cards show what each session runs with, never Camp's next-reply choice or a guess.
        let settingsCards = CampStore(stateDirectory: root.appendingPathComponent("settings-cards"))
        var claude = CampSession(id: "claude-c", sessionID: "c", provider: "Claude", sourceID: "source-c", sourceLabel: "Work", root: "/tmp", title: "Ship it", cwd: "/tmp", updated: 3, path: "", accountID: "", archived: false, model: "claude-opus-5-5", effort: "max", speed: "fast")
        let codex = CampSession(id: "codex-d", sessionID: "d", provider: "Codex", sourceID: "source-d", sourceLabel: "Personal", root: "/tmp", title: "Fix it", cwd: "/tmp", updated: 4, path: "", accountID: "", archived: false, model: "sol", effort: "high", speed: "ultrafast")
        let unknown = CampSession(id: "codex-e", sessionID: "e", provider: "Codex", sourceID: "source-d", sourceLabel: "Personal", root: "/tmp", title: "Old", cwd: "/tmp", updated: 1, path: "", accountID: "", archived: false)
        settingsCards.applyImport(ImportResult(sessions: [claude, codex, unknown], sources: [], errors: []))
        precondition(ModelMenu(store: settingsCards, session: claude).settings.cardText == "Max effort · Fast")
        precondition(ModelMenu(store: settingsCards, session: codex).settings.cardText == "High effort · Ultra Fast")
        let blankCard = ModelMenu(store: settingsCards, session: unknown).settings
        precondition(blankCard.cardText.isEmpty && blankCard.cardModel == "Model not recorded", "An unknown setting is left out, never shown as Default")
        precondition(ModelMenu(store: settingsCards, session: unknown, expanded: true).settings.effortTitle == "Same as session")
        let header = ModelMenu(store: settingsCards, session: claude, expanded: true).settings
        precondition(header.effortTitle == "Session · Max" && header.displayedModel == "Session · claude-opus-5-5")
        precondition(header.effortEntries[1].title == "Same as session · Max" && header.effortEntries[1].checked)
        precondition(header.speedTitle == "Session · Fast" && header.speedEntries[1].title == "Same as session · Fast" && header.speedEntries[1].checked)
        precondition(ModelSettingsMenu.settingsText(effort: "none", speed: "") == "No reasoning" && ModelSettingsMenu.settingsText(effort: "high", speed: "fast") == "High effort · Fast")
        settingsCards.modelTuning[claude.id] = [claude.model: ModelTuning(effort: "low", speed: "standard")]
        let picked = ModelMenu(store: settingsCards, session: claude).settings
        precondition(picked.effortTitle == "Low" && picked.cardText == "Max effort · Fast", "A next-reply choice changes the header, not the card")
        claude.effort = "xhigh"; claude.speed = "standard"; claude.ultracode = true
        let ultracode = ModelMenu(store: settingsCards, session: claude).settings
        precondition(ultracode.cardText == "Ultracode · Extra high effort" && ultracode.effortEntries.contains { $0.title == "Camp replies run without Ultracode" })
        // Reads that found nothing keep earlier values; an effort read settles ultracode.
        var observed = codex; observed.effort = "ultra"; observed.speed = "fast"
        settingsCards.applyActivity(ActivityResult(activity: [], sessions: [observed, claude], models: [:], errors: [:]))
        var blank = codex; blank.effort = nil; blank.speed = nil
        settingsCards.applyImport(ImportResult(sessions: [claude, blank, unknown], sources: [], errors: []))
        precondition(settingsCards.sessions.first { $0.id == codex.id }.map { $0.effort == "ultra" && $0.speed == "fast" } == true, "A scan without settings wiped live-filled values")
        var unread = claude; unread.effort = nil; unread.ultracode = nil
        settingsCards.applyActivity(ActivityResult(activity: [], sessions: [unread], models: [:], errors: [:]))
        precondition(settingsCards.sessions.first { $0.id == claude.id }?.ultracode == true)
        var off = claude; off.ultracode = nil
        settingsCards.applyActivity(ActivityResult(activity: [], sessions: [off], models: [:], errors: [:]))
        precondition(settingsCards.sessions.first { $0.id == claude.id }.map { $0.ultracode == nil && $0.effort == "xhigh" } == true)
        let running = LiveState(id: claude.id, sourceID: claude.sourceID, state: "running", model: "claude-opus-5-5", children: [], owner: "Claude Code", pid: 2, effort: "xhigh", ultracode: true)
        settingsCards.applyActivity(ActivityResult(activity: [running], sessions: [], models: [:], errors: [:]))
        precondition(settingsCards.reportedSettings(off)?.ultracode == true && settingsCards.sessionSettings(off) == ReportedModelSettings(model: "claude-opus-5-5", effort: "xhigh", speed: "standard", ultracode: true))
        store.applyActivity(ActivityResult(activity: [external], sessions: [], models: [:], errors: [:]))
        precondition(store.reportedSettings(b)?.effort == nil, "Missing runtime metadata must stay unknown")
        store.move(b.id, .done)
        precondition(store.stage(b) == .progress)
        store.sourceFilter = "active"; store.search = ""
        precondition(store.filtered.map(\.id) == [b.id])
        store.selectModel(a, "gpt-6-luna")
        precondition(CampStore(stateDirectory: root).modelChoices[a.id] == "gpt-6-luna")
        store.applyActivity(ActivityResult(activity: [], sessions: [], models: [:], errors: [b.sourceID: "offline"]))
        precondition(store.activity[b.id]?.state == "running" && store.stage(b) == .progress, "A failed poll keeps the last confirmed turn")
        let later = Date().addingTimeInterval(CampStore.liveGrace + 1); store.clock = { later }
        store.applyActivity(ActivityResult(activity: [], sessions: [], models: [:], errors: [b.sourceID: "offline"]))
        precondition(store.activity[b.id]?.state == "unknown" && store.stage(b) == .attention)
        store.clock = Date.init
        store.applyActivity(ActivityResult(activity: [external], sessions: [], models: [:], errors: [:]))
        let idle = LiveState(id: b.id, sourceID: b.sourceID, state: "idle", model: "opus", children: [], owner: "Claude Code", pid: 123)
        store.applyActivity(ActivityResult(activity: [idle], sessions: [], models: [:], errors: [:]))
        precondition(store.stage(b) == .attention)
        store.modelCatalogs[a.sourceID] = [
            ModelOption(id: "sol", label: "Sol", efforts: ["low", "ultra"], speeds: ["standard", "fast", "ultrafast"]),
            ModelOption(id: "luna", label: "Luna", efforts: ["low", "max"], speeds: ["standard", "fast"])]
        store.selectModel(a, "sol"); store.tune(a, effort: "ultra", speed: "ultrafast")
        precondition(store.tuning(a) == ModelTuning(effort: "ultra", speed: "ultrafast"))
        store.selectModel(a, "luna")
        precondition(store.tuning(a).speed.isEmpty, "An untouched speed follows the session")
        store.tune(a, effort: "max", speed: "fast")
        store.selectModel(a, "sol")
        precondition(store.tuning(a).speed == "ultrafast")
        store.tune(a, speed: "")
        precondition(store.tuning(a) == ModelTuning(effort: "ultra"))
        store.tune(a, speed: "ultrafast")
        let restarted = CampStore(stateDirectory: root)
        precondition(restarted.tuning(a) == store.tuning(a))
        store.selectModel(a, "luna"); store.tune(a, speed: "ultrafast")
        precondition(store.tuning(a).speed == "fast")
        let tuningPermissions = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("model-tuning.json").path)
        precondition(tuningPermissions[.posixPermissions] as? Int == 0o600)
        // Saved choices from before speed could follow the session held "standard"
        // for every untouched choice. They now follow the session; explicit picks
        // saved since then stay.
        let migrated = root.appendingPathComponent("migrated")
        try FileManager.default.createDirectory(at: migrated, withIntermediateDirectories: true)
        try Data(#"{"codex-a":{"sol":{"effort":"high","speed":"standard"},"luna":{"effort":"low","speed":"fast"}}}"#.utf8).write(to: migrated.appendingPathComponent("model-tuning.json"))
        let upgraded = CampStore(stateDirectory: migrated)
        precondition(upgraded.modelTuning[a.id] == ["sol": ModelTuning(effort: "high"), "luna": ModelTuning(effort: "low", speed: "fast")])
        upgraded.modelCatalogs = store.modelCatalogs; upgraded.selectModel(a, "sol"); upgraded.tune(a, speed: "standard")
        precondition(CampStore(stateDirectory: migrated).modelTuning[a.id]?["sol"] == ModelTuning(effort: "high", speed: "standard"), "An explicit Standard was migrated away")
        store.selectedID = a.id; store.conversations[a.id] = LocalConversation(session: a, history: [], prompt: "fixture")
        store.draft = "First queued prompt"; store.enqueueDraft()
        store.draft = "Second queued prompt"; store.enqueueDraft()
        precondition(store.queued(a).map(\.text) == ["First queued prompt", "Second queued prompt"])
        precondition(!store.queuePaused && store.draft.isEmpty)
        let queued = store.queued(a)[0]
        precondition(queued.model == "luna" && queued.speed == "fast")
        let savedQueue = CampStore(stateDirectory: root)
        precondition(savedQueue.queuePaused && savedQueue.queued(a).count == 2)
        store.editQueued(queued)
        precondition(store.draft == queued.text && store.queued(a).count == 1)
        store.removeQueued(store.queued(a)[0])
        precondition(store.queued(a).isEmpty)
        store.draft = "Uncertain delivery"; store.enqueueDraft()
        store.queuedPrompts[0].state = "sending"; store.saveQueue()
        let recovered = CampStore(stateDirectory: root)
        precondition(recovered.queued(a)[0].state == "needsReview" && recovered.queuePaused)
        store.queuedPrompts[0].state = "running"; store.saveQueue()
        precondition(store.queued(a).isEmpty)
        precondition(CampStore(stateDirectory: root).queued(a)[0].state == "needsReview")
        let queuePermissions = try FileManager.default.attributesOfItem(atPath: root.appendingPathComponent("queued-prompts.json").path)
        precondition(queuePermissions[.posixPermissions] as? Int == 0o600)
        // Banners are errors unless marked otherwise; a missing project folder offers Finder.
        store.banner = "Something failed"
        precondition(store.bannerTone == .error)
        store.showBanner("Saved to Camp", tone: .success)
        precondition(store.bannerTone == .success && store.banner == "Saved to Camp")
        store.banner = "Another failure"
        precondition(store.bannerTone == .error)
        let moved = CampSession(id: "moved", sessionID: "m", provider: "Codex", sourceID: a.sourceID, sourceLabel: a.sourceLabel, root: "/tmp", title: "Moved", cwd: root.path + "/gone/deeper", updated: 1, path: "", accountID: "", archived: false)
        let missing = "Restore the project folder \(moved.cwd) before resuming this session"
        store.banner = missing; store.offerMissingFolder(moved, message: missing)
        precondition(store.bannerAction?.message == missing && store.bannerAction?.title == "Show in Finder")
        store.bannerAction = nil; store.offerMissingFolder(a, message: "Restore the selected profile before resuming this session")
        precondition(store.bannerAction == nil)
        store.banner = ""
        let sync = CampStore(stateDirectory: root.appendingPathComponent("sync"))
        sync.sessions = [a, b]; sync.selectedID = a.id; sync.draft = "Keep my unsent words"
        sync.search = "apple"; sync.sourceFilter = "Codex"; sync.view = "Chat"
        sync.banner = "Keep provider feedback"; sync.conversations[a.id] = LocalConversation(session: a, history: [], prompt: "fixture")
        var renamed = b; renamed.title = "Automatically discovered update"
        sync.applyImport(ImportResult(sessions: [renamed], sources: [], errors: []))
        precondition(sync.selectedID == a.id && sync.sessions.contains(a))
        precondition(sync.draft == "Keep my unsent words" && sync.search == "apple" && sync.sourceFilter == "Codex" && sync.view == "Chat")
        precondition(sync.banner == "Keep provider feedback" && sync.sessions.first { $0.id == b.id }?.title == renamed.title)
        sync.applyHistory(Transcript(messages: [Message(id: "stale", role: "assistant", text: "old read")], total: 1), sessionID: a.id)
        precondition(sync.messages.isEmpty)
        sync.conversations.removeValue(forKey: a.id)
        sync.applyHistory(Transcript(messages: [Message(id: "new", role: "assistant", text: "Automatically refreshed reply")], total: 1), sessionID: a.id)
        precondition(sync.messages.last?.text == "Automatically refreshed reply" && sync.historyTotal == 1)
        sync.applyHistory(Transcript(messages: [], total: 0), sessionID: b.id)
        precondition(sync.messages.count == 1 && sync.draft == "Keep my unsent words")
        sync.applyImport(ImportResult(sessions: [], sources: [], errors: ["Profile unavailable"], failedRoots: ["/tmp"]))
        precondition(sync.sessions.count == 2 && sync.importError == "Profile unavailable")
        precondition(sync.localHealth == LocalSyncHealth(state: .problem, title: "Local sync needs attention", detail: "Profile unavailable"))
        sync.selectedID = nil
        sync.applyImport(ImportResult(sessions: [b], sources: [], errors: []))
        precondition(sync.sessions == [b] && sync.selectedID == b.id && sync.importError.isEmpty)
        precondition(sync.localHealth.state == .ok && sync.localHealth.title == "Local on this Mac")
        let log = root.appendingPathComponent("live.jsonl")
        try Data("first\n".utf8).write(to: log)
        let watcher = TranscriptWatch()
        var notifications = 0
        watcher.observe([root.path, log.path]) { notifications += 1 }
        let handle = try FileHandle(forWritingTo: log); try handle.seekToEnd()
        try handle.write(contentsOf: Data("append\n".utf8)); try handle.close()
        for _ in 0..<50 { if notifications > 0 { break }; try await Task.sleep(for: .milliseconds(10)) }
        precondition(notifications > 0, "A transcript append must deliver a filesystem notification within 500 ms")
        notifications = 0
        try Data("replacement\n".utf8).write(to: log, options: .atomic)
        for _ in 0..<50 { if notifications > 0 { break }; try await Task.sleep(for: .milliseconds(10)) }
        precondition(notifications > 0, "Atomic replacement must reattach the watcher")
        notifications = 0
        let replacement = try FileHandle(forWritingTo: log); try replacement.seekToEnd()
        try replacement.write(contentsOf: Data("after replacement\n".utf8)); try replacement.close()
        for _ in 0..<50 { if notifications > 0 { break }; try await Task.sleep(for: .milliseconds(10)) }
        precondition(notifications > 0, "The replacement file must stay live")
        watcher.stop()
        for background in [false, true] {
            let rejected = CampStore(stateDirectory: root.appendingPathComponent("rejected-\(background)"), conversationProcess: {
                fixtureProcess("rejected")
            })
            rejected.sessions = [a, b]; rejected.selectedID = a.id; rejected.view = "Chat"
            rejected.draft = "Preserve this rejected prompt"
            precondition(rejected.start(a, prompt: rejected.draft, model: "", tuning: ModelTuning(), notifyCompletion: false))
            rejected.draft = ""
            if background { rejected.selectedID = b.id; rejected.draft = "Another session's draft" }
            for _ in 0..<200 {
                if rejected.conversations[a.id] == nil { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            precondition(rejected.conversations[a.id] == nil, "A rejected turn must finish")
            if background {
                precondition(rejected.draft == "Another session's draft", "A background failure must not overwrite the visible draft")
                rejected.open(a)
                precondition(rejected.draft == "Preserve this rejected prompt", "Recover the rejected prompt when returning to its original session")
            } else {
                precondition(rejected.draft == "Preserve this rejected prompt", "A rejection before acceptance must not discard the prompt")
            }
        }
        let visible = CloudSession(id: UUID().uuidString, campId: UUID().uuidString, projectId: UUID().uuidString, profileId: UUID().uuidString,
            provider: "Codex", profileLabel: "Fixture", ownerUserId: UUID().uuidString, ownerDeviceId: UUID().uuidString,
            localSessionId: UUID().uuidString, title: "Live session", model: "fixture", state: "idle", stage: "Ready", shared: false,
            allowRequests: false, externalOwner: false, revision: 1, transcriptRevision: 0, permissionRevision: 1, updatedAt: Date(),
            executionLocation: "local", executionEpoch: 1)
        var history = visible; history.id = UUID().uuidString; history.title = "Saved implementation"; history.historyOnly = true
        let historyCopy = try CampWire.decoder().decode(CloudSession.self, from: CampWire.encoder().encode(history))
        precondition(historyCopy.isHistoryOnly && CloudPlanningExecution(session: historyCopy) == nil)
        precondition(CloudPlanningExecution(session: visible)?.location == "local")
        store.applyCloud([visible, historyCopy], projects: [])
        precondition(store.sessions.contains { $0.id == "camp:" + visible.id })
        precondition(store.sessionCardActions(store.sessions.first { $0.id == "camp:" + visible.id }!) == [.open, .stages, .project],
            "A Camp session's menus offer no local permissions or share")
        precondition(!store.sessions.contains { $0.id == "camp:" + history.id }, "Archived source became an ordinary board or recent-session card")
        precondition(store.cloudSessions["camp:" + history.id]?.isHistoryOnly == true, "Archived history lost its access/provenance record")
        let localPlanID = store.planning.create(planners: [.init(session: a, model: "fixture-model", tuning: .init())], mode: .single)!
        let localPlan = store.planning.ticket(localPlanID)!
        precondition(store.sessions.contains { $0.id == localPlanID })
        let linkScope = CloudScope(origin: "https://camp.example", userId: visible.ownerUserId, campId: visible.campId)
        let linkActor = CloudActor(userId: visible.ownerUserId, deviceId: visible.ownerDeviceId, email: "fixture@example.com", name: "Fixture")
        let board = CampStore(stateDirectory: root.appendingPathComponent("returned-board"))
        var linked = visible; linked.localSessionId = a.sessionID
        let share = LocalShare(id: linked.id, local: a, projectId: linked.projectId, shared: false, allowRequests: false,
            profile: CloudProfile(id: linked.profileId, ownerUserId: linkActor.userId, ownerDeviceId: linkActor.deviceId,
                provider: a.provider, localId: "fixture", label: "Fixture"), remote: linked, syncToCloud: true)
        try await board.cloud.cache!.saveShare(share, scope: linkScope, expectedEpoch: 0)
        board.sessions = [a]
        board.sharing.attach(scope: linkScope, actor: linkActor, transport: nil)
        for _ in 0..<100 where !board.sharing.ready { try await Task.sleep(for: .milliseconds(10)) }
        precondition(board.sharing.ready)
        board.applyCloud([linked], projects: [])
        precondition(board.visibleSessions.map(\.id) == [a.id], "A private local copy must keep one original card")
        linked.executionLocation = "cloud"
        board.applyCloud([linked], projects: [])
        precondition(board.visibleSessions.map(\.id) == ["camp:" + linked.id], "The cloud ticket must replace the source card")
        board.selectedID = "camp:" + linked.id
        linked.executionLocation = "local"; linked.executionEpoch = 3
        linked.profileId = UUID().uuidString; linked.localSessionId = UUID().uuidString
        board.applyCloud([linked], projects: [])
        precondition(board.visibleSessions.map(\.id) == ["camp:" + linked.id], "Returning must not resurrect the old source card")
        precondition(board.selectedID == "camp:" + linked.id, "Returning switched to stale source history")
        precondition(board.shareSource(board.selected!) == nil, "Returned history resolved to the original provider conversation")
        precondition(board.sessions.contains(a), "Hiding the old source must preserve it locally")
        precondition(board.executionLocationLabel(board.selected!) == "Owner’s Mac", "A foreign execution device was labelled This Mac")
        board.applyCloud([], projects: [])
        precondition(board.visibleSessions.map(\.id) == [a.id], "Disconnect must restore the retained local source")
        board.sharing.attach(scope: nil, actor: nil, transport: nil)
        let savedLink = PlanPromotionLink(planId: UUID().uuidString, localUpdated: localPlan.updated, fingerprint: try LocalPlanImport.fingerprint(localPlan))
        try await store.cloud.cache!.savePlanPromotion(JSONEncoder().encode(PlanPromotionState(links: [localPlanID: savedLink])), scope: linkScope, expectedEpoch: 0)
        store.planPromotion.attach(scope: linkScope, actor: linkActor, transport: NoPromotionWork(), sessions: [])
        for _ in 0..<100 where !store.planPromotion.ready { try await Task.sleep(for: .milliseconds(10)) }
        precondition(store.planPromotion.ready && !store.sessions.contains { $0.id == localPlanID }, "A saved local snapshot stayed duplicated on the board")
        precondition(store.planning.ticket(localPlanID) == localPlan, "Linking deleted the local recovery copy")
        store.planning.edit(localPlanID) { $0.brief = "New local work after the copy" }
        precondition(store.sessions.contains { $0.id == localPlanID }, "Newer local work disappeared behind an old saved copy")
        store.planPromotion.attach(scope: nil, actor: nil, transport: nil, sessions: [])
        precondition(store.sessions.contains { $0.id == localPlanID })
        // Review result's Open transcript reaches the session a request ran in.
        precondition(store.openCampSession(visible.id) && store.selectedID == "camp:" + visible.id, "Open transcript did not open the request's session")
        precondition(!store.openCampSession(UUID().uuidString) && store.banner == "This session isn't available on this Mac", "A missing session must say so")
        print("PASS: native state, transcript notifications, queues, rejected prompt recovery and archived history visibility")
    }
}
