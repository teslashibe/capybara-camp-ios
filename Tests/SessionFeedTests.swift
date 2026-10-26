import Foundation
import Combine
import CoreServices
import SQLite3

// Stands in for FSEvents so a test decides exactly which events arrive.
final class FakeEventSource: FileEventSource, @unchecked Sendable {
    private(set) var paths: [String] = []
    private var handler: (@Sendable ([FileEvent]) -> Void)?
    func start(paths: [String], handler: @escaping @Sendable ([FileEvent]) -> Void) { self.paths = paths; self.handler = handler }
    func stop() { paths = []; handler = nil }
    func emit(_ path: String, flags: Int = kFSEventStreamEventFlagItemModified) { handler?([FileEvent(path: path, flags: UInt32(flags))]) }
}

@main struct SessionFeedTests {
    @MainActor static func eventually(_ message: String, timeout: Double = 3, _ test: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if test() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        preconditionFailure(message)
    }
    // Waits for the condition and returns how long it took, in milliseconds.
    @MainActor static func timed(_ message: String, timeout: Double = 3, _ test: () -> Bool) async throws -> Int {
        let started = Date()
        try await eventually(message, timeout: timeout, test)
        return Int(Date().timeIntervalSince(started) * 1000)
    }
    static func folder(_ name: String) throws -> String {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + "-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // FSEvents and the helper report resolved paths (/private/var/...).
        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard realpath(url.path, &resolved) != nil else { throw CampError.message("Could not resolve a test folder") }
        return String(cString: resolved)
    }
    static func requests(_ log: String) -> [[String: Any]] {
        guard let text = try? String(contentsOfFile: log, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }
    static func session(_ id: String, root: String = "/tmp", updated: Double = 1, title: String = "Card") -> CampSession {
        CampSession(id: "Claude:\(root):\(id)", sessionID: id, provider: "Claude", sourceID: "Claude:\(root)", sourceLabel: "Fixture", root: root,
                    title: title, cwd: root, updated: updated, path: "", accountID: "", archived: false)
    }

    @MainActor static func main() async throws {
        try classifier()
        try await coalescing()
        try await applyRules()
        try await watches()
        try await endToEnd()
        print("PASS: session feed classifier, request coalescing, drop rescans, restart, store apply cadence, watches and the real helper end to end")
    }

    @MainActor static func classifier() throws {
        testCase("classifier")
        let codex = CampSource(id: "Codex:/u/.codex", provider: "Codex", root: "/u/.codex", label: ".codex", count: 0)
        let claude = CampSource(id: "Claude:/u/.claude", provider: "Claude", root: "/u/.claude", label: ".claude", count: 0)
        let paths = SessionFeedPaths(sources: [codex, claude])
        precondition(Set(paths.watched) == ["/u/.claude/projects", "/u/.claude/sessions", "/u/.codex/sessions", "/u/.codex/archived_sessions", "/u/Library/Application Support/Claude/claude-code-sessions"],
                     "The Codex root itself must stay out of the stream")
        let modified = UInt32(kFSEventStreamEventFlagItemModified), directory = UInt32(kFSEventStreamEventFlagItemIsDir | kFSEventStreamEventFlagItemRenamed)
        let cases: [(String, UInt32, [FeedChange])] = [
            ("/u/.claude/projects/p/abc.jsonl", modified, [.path("/u/.claude/projects/p/abc.jsonl")]),
            ("/u/.claude/projects/p/agent-1.jsonl", modified, []),
            ("/u/.claude/projects/p/sessions-index.json", modified, []),
            ("/u/.claude/projects/p", directory, [.path("/u/.claude/projects/p")]),
            ("/u/.claude/projects", directory, [.rescan(claude.id)]),
            ("/u/.claude/projects/p/abc/subagents/agent-2.jsonl", modified, [.children(claude.id + ":abc")]),
            ("/u/.claude/projects/p/abc/tool-results/x.txt", modified, []),
            ("/u/.claude/projects/p/memory/notes.md", modified, []),
            ("/u/.claude/sessions/123.json", modified, [.activity(claude.id)]),
            ("/u/Library/Application Support/Claude/claude-code-sessions/a/b/local_1.json", modified, [.path("/u/Library/Application Support/Claude/claude-code-sessions/a/b/local_1.json")]),
            ("/u/Library/Application Support/Claude/claude-code-sessions/a/b/local_1.json.tmp", modified, []),
            ("/u/Library/Application Support/Claude/claude-code-sessions/a", directory, [.path("/u/Library/Application Support/Claude/claude-code-sessions/a")]),
            ("/u/.codex/sessions/2026/10/25/rollout.jsonl", modified, [.path("/u/.codex/sessions/2026/10/25/rollout.jsonl")]),
            ("/u/.codex/archived_sessions/rollout.jsonl.zst", modified, [.path("/u/.codex/archived_sessions/rollout.jsonl.zst")]),
            ("/u/.codex/sessions/2026", directory, [.path("/u/.codex/sessions/2026")]),
            ("/u/.codex/logs_2.sqlite-wal", modified, []),
            ("/u/.codex/worktrees/a/b.swift", modified, []),
            ("/elsewhere/file.jsonl", modified, []),
            ("/u/.claude/projects/p", UInt32(kFSEventStreamEventFlagMustScanSubDirs), [.rescan(claude.id)]),
            ("/u/.codex/sessions", UInt32(kFSEventStreamEventFlagUserDropped), [.rescan(codex.id)]),
            ("/", UInt32(kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagMustScanSubDirs), [.rescan(codex.id), .rescan(claude.id)]),
            ("/u/.codex/sessions", UInt32(kFSEventStreamEventFlagRootChanged), [.rescan(codex.id), .discover]),
        ]
        for (path, flags, expected) in cases {
            let actual = paths.classify(FileEvent(path: path, flags: flags))
            precondition(Set(actual) == Set(expected), "\(path): \(actual) instead of \(expected)")
        }
    }

    @MainActor static func coalescing() async throws {
        testCase("coalescing", seconds: 60)
        let root = try folder("camp-feed")
        let log = root + "/requests.jsonl"
        let events = FakeEventSource()
        var delay = "0"
        var processes: [Process] = []
        let feed = SessionFeed(makeProcess: {
            let p = fixtureProcess("session-feed-echo", [root, log, delay]); processes.append(p); return p
        }, makeEventSource: { events })
        var snapshots: [ImportResult] = [], diffs: [SessionFeedDiff] = []
        feed.snapshot = { snapshots.append($0) }
        feed.changed = { diffs.append($0) }
        feed.start()
        precondition(feed.phase == .starting)
        try await eventually("snapshot parts were not joined") { snapshots.count == 1 && feed.phase == .live }
        precondition(snapshots[0].sessions.map(\.sessionID) == ["seed-a", "seed-b"] && snapshots[0].sources.first?.root == root)
        precondition(Set(events.paths) == [root + "/projects", root + "/sessions", URL(fileURLWithPath: root).deletingLastPathComponent().path + "/Library/Application Support/Claude/claude-code-sessions"])
        // The watches start after the snapshot, so a rescan closes the gap.
        try await eventually("gap rescan missing") { requests(log).count == 1 && feed.inFlight == nil }
        precondition(requests(log)[0]["rescan"] as? [String] == ["Claude:" + root])

        // Leading edge: after a quiet spell the first change goes at once.
        try await Task.sleep(for: .milliseconds(300))
        let first = root + "/projects/p/one.jsonl"
        try FileManager.default.createDirectory(atPath: root + "/projects/p", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: first, contents: Data("{}\n".utf8))
        events.emit(first)
        let leading = try await timed("leading request missing") { requests(log).count == 2 }
        precondition(leading < 200, "The first change waited \(leading) ms")
        try await eventually("diff missing") { diffs.last?.upserts.first?.sessionID == "one" }

        // A burst becomes at most four requests a second.
        for index in 0..<50 {
            events.emit(root + "/projects/p/burst-\(index).jsonl")
            try await Task.sleep(for: .milliseconds(20))
        }
        try await eventually("burst not drained") { feed.inFlight == nil && (requests(log).last?["paths"] as? [String])?.contains(root + "/projects/p/burst-49.jsonl") == true }
        let burst = requests(log).dropFirst(2)
        let burstPaths = burst.flatMap { $0["paths"] as? [String] ?? [] }
        precondition(Set(burstPaths).count == 50 && burst.count <= 6, "\(burst.count) requests for a one-second burst")
        let times = burst.compactMap { $0["receivedAt"] as? Double }
        for (earlier, later) in zip(times, times.dropFirst()) { precondition(later - earlier >= 200, "Requests were \(later - earlier) ms apart") }

        // Dropped events and new roots ask for a rescan or discovery, not paths.
        try await Task.sleep(for: .milliseconds(300))
        events.emit(root + "/projects", flags: kFSEventStreamEventFlagMustScanSubDirs)
        try await eventually("drop did not rescan") { (requests(log).last?["rescan"] as? [String]) == ["Claude:" + root] && feed.inFlight == nil }
        try await Task.sleep(for: .milliseconds(300))
        events.emit(root + "/projects", flags: kFSEventStreamEventFlagRootChanged)
        try await eventually("root change did not discover") { requests(log).last?["discover"] as? Bool == true && feed.inFlight == nil }
        // Registry and subagent events go to the store without a request.
        var activity: Set<String> = [], children: Set<String> = []
        feed.activityDirty = { activity.formUnion($0) }
        feed.childrenDirty = { children.formUnion($0) }
        let before = requests(log).count
        events.emit(root + "/sessions/42.json")
        events.emit(root + "/projects/p/one/subagents/agent-a.jsonl")
        try await eventually("registry or subagent change not forwarded") { activity == ["Claude:" + root] && children == ["Claude:" + root + ":one"] }
        try await Task.sleep(for: .milliseconds(300))
        precondition(requests(log).count == before, "A registry event must not reach the helper")
        // Too many paths for one request: the profile is re-read instead.
        feed.apply(Set((0..<(SessionFeed.pathLimit + 10)).map { .path(root + "/projects/p/many-\($0).jsonl") }))
        try await eventually("overflow request missing") { requests(log).count == before + 1 && feed.inFlight == nil }
        let overflow = requests(log).last!
        precondition((overflow["paths"] as? [String])?.count == SessionFeed.pathLimit && overflow["rescan"] as? [String] == ["Claude:" + root])
        // Long paths stay under the helper's 1 MiB line limit the same way.
        let long = String(repeating: "x", count: 260)
        feed.apply(Set((0..<4000).map { .path(root + "/projects/" + long + "/s-\($0).jsonl") }))
        try await eventually("long-path request missing") { requests(log).count == before + 2 && feed.inFlight == nil }
        let budget = requests(log).last!, sent = budget["paths"] as? [String] ?? []
        precondition(sent.reduce(0) { $0 + $1.utf8.count + 3 } <= SessionFeed.byteBudget && sent.count < 4000 && budget["rescan"] as? [String] == ["Claude:" + root], "A request passed the byte budget")

        // One request in flight; changes made meanwhile ride the next one.
        feed.stop()
        precondition(feed.phase == .stopped)
        try await eventually("stopped feed kept its helper") { processes.allSatisfy { !$0.isRunning } }
        try? FileManager.default.removeItem(atPath: log)
        delay = "300"
        feed.start()
        try await eventually("restarted feed not live") { feed.phase == .live && requests(log).count == 1 && feed.inFlight == nil }
        try await Task.sleep(for: .milliseconds(300))
        events.emit(root + "/projects/p/a.jsonl")
        try await eventually("first slow request not sent") { feed.inFlight != nil }
        let held = feed.inFlight
        events.emit(root + "/projects/p/b.jsonl"); events.emit(root + "/projects/p/c.jsonl")
        try await Task.sleep(for: .milliseconds(100))
        precondition(feed.inFlight == held, "A second request went out before the first was answered")
        try await eventually("carried changes not sent") { requests(log).count == 3 }
        precondition(Set(requests(log)[2]["paths"] as? [String] ?? []) == [root + "/projects/p/b.jsonl", root + "/projects/p/c.jsonl"])

        // A helper that dies is restarted, and its snapshot replaces the cards.
        var phases: [SessionFeed.Phase] = []
        feed.stateChanged = { phases.append(feed.phase) }
        let count = snapshots.count
        processes.last?.terminate()
        try await eventually("feed did not reconnect", timeout: 5) { snapshots.count == count + 1 && feed.phase == .live }
        precondition(phases.contains(.reconnecting))

        // The store shows a new transcript once the feed answers.
        let store = CampStore(stateDirectory: URL(fileURLWithPath: try folder("camp-feed-store")), feed: feed)
        feed.stop(); delay = "0"
        store.refresh()
        try await eventually("store did not take the snapshot") { store.sessions.contains { $0.sessionID == "seed-b" } && feed.inFlight == nil && feed.phase == .live }
        // This test binary has no bundled helper for Claude's live status.
        try await eventually("activity call did not finish") { !store.activityError.isEmpty }
        store.activityError = ""
        precondition(store.localHealth == LocalSyncHealth(state: .ok, title: "Local on this Mac", detail: "Live updates from Claude"), "The sidebar named a provider without profiles")
        try await Task.sleep(for: .milliseconds(300))
        let written = root + "/projects/p/written.jsonl"
        FileManager.default.createFile(atPath: written, contents: Data("{}\n".utf8))
        events.emit(written)
        let shown = try await timed("written transcript never reached the store") { store.sessions.contains { $0.sessionID == "written" } }
        print("fixture helper: file event to card in \(shown) ms")
        precondition(shown < 500)
        feed.wake()
        precondition(store.localHealth.detail == "Catching up after sleep")
        try await eventually("wake catch-up did not finish") { store.localHealth.state == .ok }
        feed.stop()
    }

    @MainActor static func applyRules() async throws {
        testCase("apply rules", seconds: 60)
        let directory = URL(fileURLWithPath: try folder("camp-feed-apply"))
        let store = CampStore(stateDirectory: directory)
        var assignments = 0
        let watcher = store.$sessions.dropFirst().sink { _ in assignments += 1 }
        defer { watcher.cancel() }
        let a = session("a", updated: 10), b = session("b", updated: 9), c = session("c", root: "/failed", updated: 8)
        store.applyFeed(SessionFeedDiff(seq: 1, upserts: [a, b, c]))
        try await eventually("insert not applied") { store.feedSettled && store.sessions.count == 3 }
        precondition(store.sessions.map(\.sessionID) == ["a", "b", "c"] && assignments == 1, "One diff is one board update")
        // A rename applies within 250 ms; a time-only move waits for the second.
        var renamed = b; renamed.title = "Renamed"
        store.applyFeed(SessionFeedDiff(seq: 2, upserts: [renamed]))
        let rename = try await timed("rename not applied") { store.sessions.first { $0.id == b.id }?.title == "Renamed" }
        precondition(rename <= 400, "A rename waited \(rename) ms")
        let moved = session("b", updated: 20, title: "Renamed")
        store.applyFeed(SessionFeedDiff(seq: 3, upserts: [moved]))
        try await Task.sleep(for: .milliseconds(500))
        precondition(store.sessions.first?.sessionID == "a", "A time-only change applied before its one-second slot")
        try await eventually("time-only change never applied") { store.sessions.first?.sessionID == "b" }
        // Coalescing: many diffs inside one slot become one assignment.
        try await eventually("settle") { store.feedSettled }
        let before = assignments
        var titled = a
        for index in 0..<20 { titled.title = "Title \(index)"; store.applyFeed(SessionFeedDiff(seq: Int64(4 + index), upserts: [titled])) }
        try await eventually("burst not applied") { store.feedSettled && store.sessions.first { $0.id == a.id }?.title == "Title 19" }
        precondition(assignments - before <= 2, "\(assignments - before) board updates for one burst")
        // Removal keeps the open chat, a running conversation and failed profiles.
        store.selectedID = a.id
        store.conversations[b.id] = LocalConversation(session: b, history: [], prompt: "fixture")
        let failed = SessionFeedStatus(sources: [], errors: ["Fixture: unavailable"], failedRoots: ["/failed"], homes: [])
        store.applyFeed(SessionFeedDiff(seq: 30, removed: [a.id, b.id, c.id], status: failed))
        try await eventually("status not applied") { store.feedSettled && store.importError == "Fixture: unavailable" }
        precondition(Set(store.sessions.map(\.id)) == [a.id, b.id, c.id], "Removal dropped a retained card")
        // The helper sends a removal once: the store applies it again once the
        // card is no longer kept.
        store.selectedID = nil; store.conversations.removeValue(forKey: b.id)
        try await eventually("a kept removal never applied") { store.feedSettled && Set(store.sessions.map(\.id)) == [c.id] }
        store.applyFeed(SessionFeedDiff(seq: 31, status: SessionFeedStatus(sources: [], errors: [], failedRoots: [], homes: [])))
        try await eventually("removal not applied") { store.feedSettled && store.sessions.isEmpty && store.importError.isEmpty }
        // The saved index is written once, then at most every 30 s.
        let index = directory.appendingPathComponent("session-index.json")
        try await eventually("first index save missing") { FileManager.default.fileExists(atPath: index.path) }
        let saved = try Data(contentsOf: index)
        store.applyFeed(SessionFeedDiff(seq: 32, upserts: [session("late")]))
        try await eventually("late insert not applied") { store.feedSettled && store.sessions.count == 1 }
        try await Task.sleep(for: .milliseconds(200))
        precondition((try? Data(contentsOf: index)) == saved, "The index was saved again within 30 s")
        await store.flushSessionIndex()
        precondition(LocalSessionIndex.read(directory: directory)?.sessions.map(\.sessionID) == ["late"], "Quit did not flush the index")
        // A snapshot replaces diffs that have not been applied yet.
        let merged = SessionFeedMerge.apply(SessionFeedBatch(upserts: [a.id: a], removed: [], status: nil, structural: true), to: [session("z", updated: 30)], keep: [], failedRoots: [])
        precondition(merged.sessions.map(\.sessionID) == ["z", "a"] && merged.index[a.id] == 1 && merged.added)
        // Live activity keeps its title and settings when the stored row is resent.
        var live = session("live", updated: 5); live.title = "Live title"; live.effort = "high"
        store.applyActivity(ActivityResult(activity: [], sessions: [live], models: [:], errors: [:]))
        store.applyFeed(SessionFeedDiff(seq: 33, upserts: [session("live", updated: 6, title: "Stored title")]))
        try await eventually("live card not applied") { store.feedSettled && store.sessions.contains { $0.sessionID == "live" && $0.updated == 6 } }
        precondition(store.sessions.first { $0.sessionID == "live" }.map { $0.title == "Live title" && $0.effort == "high" } == true)
    }

    @MainActor static func watches() async throws {
        testCase("watches", seconds: 60)
        // FSEvents sees whole-file writes, including folders that appear later.
        let root = try folder("camp-fsevents")
        let source = FSEventsSource()
        let received = Locked<[String]>([])
        source.start(paths: [root + "/projects"]) { batch in received.update { $0 += batch.map(\.path) } }
        try await Task.sleep(for: .milliseconds(200))
        try FileManager.default.createDirectory(atPath: root + "/projects/p", withIntermediateDirectories: true)
        let fresh = root + "/projects/p/new.jsonl"
        FileManager.default.createFile(atPath: fresh, contents: Data("{}\n".utf8))
        let created = try await timed("FSEvents missed a new file", timeout: 2) { received.value.contains(fresh) }
        received.update { $0 = [] }
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: fresh)); try handle.seekToEnd()
        try handle.write(contentsOf: Data("{}\n".utf8)); try handle.close()
        let appended = try await timed("FSEvents missed a reopen-append", timeout: 2) { received.value.contains(fresh) }
        print("FSEvents: new file \(created) ms, reopen-append \(appended) ms")
        source.stop()

        // kqueue sees each WAL commit; root folder churn alone stays quiet.
        let codex = try folder("camp-codex-watch")
        var db: OpaquePointer?
        precondition(sqlite3_open(codex + "/state_5.sqlite", &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        precondition(sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE threads(id); INSERT INTO threads VALUES('seed');", nil, nil, nil) == SQLITE_OK)
        let signals = Locked(0)
        let queue = DispatchQueue(label: "camp-test-watch")
        let watch = CodexStoreWatch(root: codex, queue: queue) { signals.update { $0 += 1 } }
        try await Task.sleep(for: .milliseconds(100))
        precondition(sqlite3_exec(db, "INSERT INTO threads VALUES('one');", nil, nil, nil) == SQLITE_OK)
        let commit = try await timed("WAL commit not seen", timeout: 2) { signals.value > 0 }
        print("kqueue: WAL commit \(commit) ms")
        try await Task.sleep(for: .milliseconds(100))
        signals.update { $0 = 0 }
        for index in 0..<5 { try Data("{\"n\":\(index)}".utf8).write(to: URL(fileURLWithPath: codex + "/.codex-global-state.json"), options: .atomic) }
        try await Task.sleep(for: .milliseconds(300))
        precondition(signals.value == 0, "Root folder churn signalled a database change")
        // A replaced database is a new inode; the watch re-arms and signals.
        try Data("replacement".utf8).write(to: URL(fileURLWithPath: codex + "/next.sqlite"))
        try FileManager.default.removeItem(atPath: codex + "/state_5.sqlite")
        try FileManager.default.moveItem(atPath: codex + "/next.sqlite", toPath: codex + "/state_5.sqlite")
        try await eventually("replaced database not seen", timeout: 2) { signals.value > 0 }
        watch.stop()

        // A home event with the same profile folders runs no discovery.
        let home = try folder("camp-home")
        try FileManager.default.createDirectory(atPath: home + "/.claude/projects", withIntermediateDirectories: true)
        let discovered = Locked(0)
        let profiles = ProfileFolderWatch(homes: [home], queue: queue) { discovered.update { $0 += 1 } }
        try await Task.sleep(for: .milliseconds(100))
        for index in 0..<5 { try Data("{\"n\":\(index)}".utf8).write(to: URL(fileURLWithPath: home + "/.claude.json"), options: .atomic) }
        try FileManager.default.createDirectory(atPath: home + "/Documents", withIntermediateDirectories: true)
        try await Task.sleep(for: .milliseconds(400))
        precondition(discovered.value == 0, "A non-profile change in the home ran discovery")
        try FileManager.default.createDirectory(atPath: home + "/.codex-new", withIntermediateDirectories: true)
        try await eventually("new profile folder not seen", timeout: 2) { discovered.value == 1 }
        // The new folder is watched until it holds a session store.
        try FileManager.default.createDirectory(atPath: home + "/.codex-new/sessions", withIntermediateDirectories: true)
        try await eventually("completed profile not seen", timeout: 2) { discovered.value == 2 }
        profiles.stop()
    }

    // The real helper, built with the development flag and pointed at a
    // private fixture home, so the developer's own profiles are never read.
    @MainActor static func endToEnd() async throws {
        testCase("end to end", seconds: 90)
        let fixture = try folder("camp-feed-e2e")
        let support = try folder("camp-feed-e2e-support")
        let claude = fixture + "/home/.claude", codex = fixture + "/home/.codex"
        try FileManager.default.createDirectory(atPath: claude + "/projects/demo", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: codex, withIntermediateDirectories: true)
        var db: OpaquePointer?
        precondition(sqlite3_open(codex + "/state_5.sqlite", &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        precondition(sqlite3_exec(db, "PRAGMA journal_mode=WAL; CREATE TABLE threads(id TEXT PRIMARY KEY, title, cwd, updated_at, updated_at_ms, rollout_path, source, archived, model);", nil, nil, nil) == SQLITE_OK)
        let helper = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("build/camp-local-dev")
        let feed = SessionFeed(makeProcess: {
            let p = Process()
            p.executableURL = helper; p.arguments = ["session-feed"]
            p.environment = ProcessInfo.processInfo.environment.merging(["CAMP_DEV_PROFILE_ROOT": fixture, "CAPY_SUPPORT": support]) { _, new in new }
            TestWatchdog.shared.track(p)
            return p
        })
        let store = CampStore(stateDirectory: URL(fileURLWithPath: try folder("camp-feed-e2e-state")), feed: feed)
        feed.start()
        try await eventually("real helper snapshot missing", timeout: 10) { feed.phase == .live && store.sources.count == 2 && feed.inFlight == nil }
        try await Task.sleep(for: .milliseconds(300))

        let transcript = claude + "/projects/demo/live.jsonl"
        try Data((#"{"type":"user","sessionId":"live","cwd":"/tmp","message":{"content":"Written live"}}"# + "\n").utf8).write(to: URL(fileURLWithPath: transcript))
        let claudeShown = try await timed("Claude transcript did not appear", timeout: 3) { store.sessions.contains { $0.sessionID == "live" && $0.title == "Written live" } }
        // Wait out the request slot so each change is measured on its own.
        try await Task.sleep(for: .milliseconds(300))
        let now = Int64(Date().timeIntervalSince1970 * 1000)
        precondition(sqlite3_exec(db, "INSERT INTO threads VALUES('thread-1','Codex live','/tmp',\(now / 1000),\(now),'','cli',0,'model');", nil, nil, nil) == SQLITE_OK)
        let codexShown = try await timed("Codex thread did not appear", timeout: 3) { store.sessions.contains { $0.sessionID == "thread-1" } }
        try await Task.sleep(for: .milliseconds(300))
        try FileManager.default.removeItem(atPath: transcript)
        precondition(sqlite3_exec(db, "DELETE FROM threads WHERE id='thread-1';", nil, nil, nil) == SQLITE_OK)
        let removed = try await timed("deleted sessions did not disappear", timeout: 3) { !store.sessions.contains { ["live", "thread-1"].contains($0.sessionID) } }
        print("real helper: Claude write to card \(claudeShown) ms, Codex commit to card \(codexShown) ms, both deletes \(removed) ms")
        precondition(claudeShown < 1000 && codexShown < 1000)
        // A new profile folder is discovered without a restart.
        try FileManager.default.createDirectory(atPath: fixture + "/home/.claude-work/projects/w", withIntermediateDirectories: true)
        try Data((#"{"type":"user","sessionId":"work","cwd":"/tmp","message":{"content":"Work profile"}}"# + "\n").utf8).write(to: URL(fileURLWithPath: fixture + "/home/.claude-work/projects/w/work.jsonl"))
        try await eventually("new profile not discovered", timeout: 5) { store.sources.count == 3 && store.sessions.contains { $0.sessionID == "work" } }
        feed.stop()
    }
}

final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.lock(); defer { lock.unlock() }; return stored }
    func update(_ change: (inout Value) -> Void) { lock.lock(); change(&stored); lock.unlock() }
}
