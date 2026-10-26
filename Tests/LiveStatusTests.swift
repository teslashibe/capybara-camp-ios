import Foundation

// Subagent load can make a status check fail or run slow. That must not move a
// running card into Needs you, file it there in board.json or send "finished".
@main struct LiveStatusTests {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("camp-live-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = CampStore(stateDirectory: root)
        let claude = CampSource(id: "claude", provider: "Claude", root: root.path, label: "Fixture", count: 1)
        let codex = CampSource(id: "codex", provider: "Codex", root: root.path, label: "Fixture", count: 1)
        func session(_ source: CampSource, _ id: String, _ title: String) -> CampSession {
            CampSession(id: source.id + ":" + id, sessionID: id, provider: source.provider, sourceID: source.id, sourceLabel: "Fixture", root: root.path, title: title, cwd: root.path, updated: 1, path: "", accountID: "", archived: false)
        }
        let parent = session(claude, "parent", "Parent with subagents")
        let prompt = session(claude, "prompt", "Subagent asking for permission")
        let orchestrator = session(codex, "parent", "Codex orchestrator")
        store.sources = [claude, codex]; store.sessions = [parent, prompt, orchestrator]
        func live(_ s: CampSession, _ state: String) -> LiveState { LiveState(id: s.id, sourceID: s.sourceID, state: state, model: "fixture", children: [], owner: s.provider, pid: 9) }
        func failed() { store.applyActivity(ActivityResult(activity: [], sessions: [], models: [:], errors: [claude.id: "Live status unavailable: context deadline exceeded"])) }
        func finished(_ s: CampSession) -> Int { store.notifications.entries.filter { $0.sessionID == s.id && $0.kind == "finished" }.count }
        func saved(_ s: CampSession) -> Stage? { CampStore(stateDirectory: root).stages[s.id] }
        var now = Date()
        store.clock = { now }

        store.applyActivity(ActivityResult(activity: [live(parent, "running"), live(prompt, "waiting")], sessions: [], models: [:], errors: [:]))
        precondition(store.stage(parent) == .progress && store.stage(prompt) == .attention, "A pending permission prompt still needs you")
        // The helper timed out while scanning subagent transcripts.
        failed()
        precondition(store.activity[parent.id]?.state == "running" && store.stage(parent) == .progress, "A failed check moved a running card")
        precondition(store.stage(prompt) == .attention, "A failed check hid a pending prompt")
        now += 30; failed()
        precondition(store.stage(parent) == .progress && store.stages[parent.id] == nil && saved(parent) == nil)
        // Status stays unavailable past the grace period: say so, without a finished turn.
        now += CampStore.liveGrace; failed()
        precondition(store.activity[parent.id]?.state == "unknown" && store.stage(parent) == .attention)
        precondition(store.stages[parent.id] == nil && saved(parent) == nil && finished(parent) == 0, "Unavailable status filed the card or sent finished")
        // The turn ended during the outage: the next good check finishes it once.
        now += 5
        store.applyActivity(ActivityResult(activity: [live(parent, "idle"), live(prompt, "waiting")], sessions: [], models: [:], errors: [:]))
        precondition(store.stage(parent) == .attention && saved(parent) == .attention && finished(parent) == 1, "A turn that ended during an outage was lost")
        // A turn still running after an outage keeps its run and finishes once.
        store.move(parent.id, .done)
        store.applyActivity(ActivityResult(activity: [live(parent, "running")], sessions: [], models: [:], errors: [:]))
        now += CampStore.liveGrace + 1; failed()
        precondition(store.activity[parent.id]?.state == "unknown")
        now += 5
        store.applyActivity(ActivityResult(activity: [live(parent, "running")], sessions: [], models: [:], errors: [:]))
        precondition(store.stage(parent) == .progress && saved(parent) == .done)
        store.applyActivity(ActivityResult(activity: [live(parent, "idle")], sessions: [], models: [:], errors: [:]))
        precondition(store.stage(parent) == .attention && finished(parent) == 2)

        // Codex observer restarts are absorbed the same way.
        store.applyCodexActivity(CodexActivityUpdate(activity: [live(orchestrator, "running")], sessions: [], errors: [:]))
        store.applyCodexActivity(CodexActivityUpdate(activity: [], sessions: [], errors: [codex.id: "Codex activity observer disconnected"]))
        precondition(store.stage(orchestrator) == .progress && store.stages[orchestrator.id] == nil)
        // A thread that reports an unreadable status shows it without being filed or finished.
        store.applyCodexActivity(CodexActivityUpdate(activity: [live(orchestrator, "unknown")], sessions: [], errors: [:]))
        precondition(store.stage(orchestrator) == .attention && saved(orchestrator) == nil && finished(orchestrator) == 0)
        store.applyCodexActivity(CodexActivityUpdate(activity: [live(orchestrator, "idle")], sessions: [], errors: [:]))
        precondition(store.stage(orchestrator) == .attention && saved(orchestrator) == .attention && finished(orchestrator) == 1)
        store.stopRuntimeObservation()
        print("PASS: failed and slow status checks keep live cards, outages never file Needs you or send finished, real prompts still need you")
    }
}
