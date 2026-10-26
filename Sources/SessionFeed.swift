import Foundation
import CoreServices
import Darwin

// The live session feed. One long-running `camp-local session-feed` sends a
// snapshot of every local card, then one diff per request. This side owns
// every watch: an FSEvents stream over the folders Claude and Codex write
// whole files to, a kqueue watch on each Codex database (FSEvents cannot see
// writes to files a writer keeps open), and folder watches that notice new
// profiles. Nothing polls; an idle library costs no timers.

struct SessionFeedStatus: Codable, Equatable, Sendable {
    let sources: [CampSource]
    let errors: [String]
    let failedRoots: [String]
    let homes: [String]
}
struct SessionFeedFrame: Decodable, Sendable {
    let type: String
    let seq: Int64?
    let upserts: [CampSession]?
    let removed: [String]?
    let status: SessionFeedStatus?
    let more: Bool?
    let message: String?
}
struct SessionFeedDiff: Sendable {
    var seq: Int64
    var upserts: [CampSession] = []
    var removed: [String] = []
    var status: SessionFeedStatus?
    var isEmpty: Bool { upserts.isEmpty && removed.isEmpty && status == nil }
}

struct FileEvent: Equatable, Sendable {
    let path: String
    let flags: UInt32
}
protocol FileEventSource: AnyObject {
    // The handler runs on the source's own queue.
    func start(paths: [String], handler: @escaping @Sendable ([FileEvent]) -> Void)
    func stop()
}

// One stream for every watched folder, with file-level events. FSEvents
// coalesces in fseventsd, accepts folders that do not exist yet and reports
// dropped history explicitly.
final class FSEventsSource: FileEventSource {
    private final class Box { let handler: @Sendable ([FileEvent]) -> Void; init(_ handler: @escaping @Sendable ([FileEvent]) -> Void) { self.handler = handler } }
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "com.capybaracamp.session-feed.events", qos: .utility)

    func start(paths: [String], handler: @escaping @Sendable ([FileEvent]) -> Void) {
        stop()
        guard !paths.isEmpty else { return }
        let box = Box(handler)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(box).toOpaque(),
            retain: { info in info.map { _ = Unmanaged<Box>.fromOpaque($0).retain(); return $0 } },
            release: { info in if let info { Unmanaged<Box>.fromOpaque(info).release() } }, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagWatchRoot |
                                             kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes)
        guard let created = FSEventStreamCreate(nil, { _, info, count, paths, flags, _ in
            guard let info else { return }
            let box = Unmanaged<Box>.fromOpaque(info).takeUnretainedValue()
            let names = unsafeBitCast(paths, to: NSArray.self)
            var events: [FileEvent] = []
            events.reserveCapacity(count)
            for index in 0..<count { if let path = names[index] as? String { events.append(FileEvent(path: path, flags: flags[index])) } }
            box.handler(events)
        }, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.1, flags) else { return }
        FSEventStreamSetDispatchQueue(created, queue)
        guard FSEventStreamStart(created) else { FSEventStreamInvalidate(created); FSEventStreamRelease(created); return }
        stream = created
    }
    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream)
        self.stream = nil
    }
    deinit { stop() }
}

private func fileIdentity(_ path: String) -> [UInt64]? {
    var info = stat()
    guard stat(path, &info) == 0 else { return nil }
    return [UInt64(UInt32(bitPattern: info.st_dev)), info.st_ino]
}

// kqueue on one Codex profile's state_5.sqlite and its WAL, re-armed when
// SQLite deletes or replaces either one. The root folder only re-arms: the
// Codex app rewrites its global state there every few seconds, so a root
// event signals only when the database or WAL inode changed.
final class CodexStoreWatch: @unchecked Sendable {
    let root: String
    private let queue: DispatchQueue
    private let changed: @Sendable () -> Void
    private var streams: [DispatchSourceFileSystemObject] = []
    private var identities: [[UInt64]?] = []
    private var pending = false
    private var stopped = false

    init(root: String, queue: DispatchQueue, changed: @escaping @Sendable () -> Void) {
        self.root = root; self.queue = queue; self.changed = changed
        queue.async { self.install() }
    }
    private var files: [String] { [root + "/state_5.sqlite-wal", root + "/state_5.sqlite"] }
    private func install() {
        streams.forEach { $0.cancel() }; streams = []
        guard !stopped else { return }
        identities = files.map(fileIdentity)
        watch(root, mask: [.write, .rename, .delete, .revoke, .link]) { [weak self] _ in
            guard let self, self.files.map(fileIdentity) != self.identities else { return }
            self.install(); self.signal()
        }
        for path in files {
            watch(path, mask: [.write, .extend, .rename, .delete, .revoke, .attrib]) { [weak self] events in
                guard let self else { return }
                if !events.isDisjoint(with: [.rename, .delete, .revoke]) { self.install() }
                self.signal()
            }
        }
    }
    private func watch(_ path: String, mask: DispatchSource.FileSystemEvent, handler: @escaping (DispatchSource.FileSystemEvent) -> Void) {
        let descriptor = Darwin.open(path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let stream = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: mask, queue: queue)
        stream.setEventHandler { [weak stream] in if let stream { handler(stream.data) } }
        stream.setCancelHandler { Darwin.close(descriptor) }
        streams.append(stream); stream.resume()
    }
    // A commit writes the WAL several times; one signal per 30 ms burst.
    private func signal() {
        guard !pending, !stopped else { return }
        pending = true
        queue.asyncAfter(deadline: .now() + .milliseconds(30)) { [weak self] in
            guard let self else { return }
            self.pending = false
            if !self.stopped { self.changed() }
        }
    }
    func stop() { queue.async { self.stopped = true; self.streams.forEach { $0.cancel() }; self.streams = [] } }
}

// Watches each home for added or removed .codex* and .claude* folders. Most
// home events are other files (Claude Code rewrites ~/.claude.json every few
// seconds), so the folder set is compared before anything else runs. A
// folder that is not a profile yet is watched until it becomes one.
final class ProfileFolderWatch: @unchecked Sendable {
    private let homes: [String]
    private let queue: DispatchQueue
    private let changed: @Sendable () -> Void
    private var streams: [DispatchSourceFileSystemObject] = []
    private var signature: [String] = []
    private var pending = false
    private var stopped = false

    init(homes: [String], queue: DispatchQueue, changed: @escaping @Sendable () -> Void) {
        self.homes = homes; self.queue = queue; self.changed = changed
        queue.async { self.signature = Self.signature(homes); self.install() }
    }
    static func complete(_ folder: String) -> Bool {
        var isDirectory: ObjCBool = false
        let manager = FileManager.default
        if manager.fileExists(atPath: folder + "/state_5.sqlite", isDirectory: &isDirectory), !isDirectory.boolValue { return true }
        return ["projects", "sessions", "archived_sessions"].contains { manager.fileExists(atPath: folder + "/" + $0, isDirectory: &isDirectory) && isDirectory.boolValue }
    }
    // Each profile-like folder with whether it already holds a session store.
    static func signature(_ homes: [String]) -> [String] {
        var result: [String] = []
        for home in homes {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: home)) ?? [] where name.hasPrefix(".codex") || name.hasPrefix(".claude") {
                var isDirectory: ObjCBool = false
                let path = home + "/" + name
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
                result.append(path + (complete(path) ? "\u{0}profile" : "\u{0}folder"))
            }
        }
        return result.sorted()
    }
    private func install() {
        streams.forEach { $0.cancel() }; streams = []
        guard !stopped else { return }
        let incomplete = signature.filter { $0.hasSuffix("\u{0}folder") }.map { String($0.dropLast(7)) }
        for path in homes + incomplete {
            let descriptor = Darwin.open(path, O_EVTONLY)
            guard descriptor >= 0 else { continue }
            let stream = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: [.write, .rename, .delete, .link], queue: queue)
            stream.setEventHandler { [weak self] in self?.schedule() }
            stream.setCancelHandler { Darwin.close(descriptor) }
            streams.append(stream); stream.resume()
        }
    }
    private func schedule() {
        guard !pending, !stopped else { return }
        pending = true
        queue.asyncAfter(deadline: .now() + .milliseconds(100)) { [weak self] in
            guard let self else { return }
            self.pending = false
            let next = Self.signature(self.homes)
            guard !self.stopped, next != self.signature else { return }
            self.signature = next; self.install(); self.changed()
        }
    }
    func stop() { queue.async { self.stopped = true; self.streams.forEach { $0.cancel() }; self.streams = [] } }
}

enum FeedChange: Hashable, Sendable {
    case path(String)       // the helper re-reads what this path can affect
    case rescan(String)     // re-read one profile
    case codex(String)      // a Codex database committed
    case discover           // the profile set may have changed
    case activity(String)   // a Claude live registry changed
    case children(String)   // a subagent transcript under this card changed
}

// Maps watched paths to what they mean. Built from the helper's profile list,
// so development fixture roots work like real ones.
struct SessionFeedPaths: Equatable, Sendable {
    struct Root: Equatable, Sendable { let id: String; let provider: String; let root: String }
    let roots: [Root]
    let desktop: [String]

    init(sources: [CampSource]) {
        roots = sources.filter { ["Codex", "Claude"].contains($0.provider) && $0.root.hasPrefix("/") }
            .map { Root(id: $0.id, provider: $0.provider, root: $0.root) }.sorted { $0.root.count > $1.root.count }
        desktop = Array(Set(roots.filter { $0.provider == "Claude" }.map { URL(fileURLWithPath: $0.root).deletingLastPathComponent().path + "/Library/Application Support/Claude/claude-code-sessions" })).sorted()
    }
    // The Codex root itself stays out of the stream: it holds worktrees,
    // builds and temp folders that can flood FSEvents.
    var watched: [String] {
        roots.flatMap { $0.provider == "Claude" ? [$0.root + "/projects", $0.root + "/sessions"] : [$0.root + "/sessions", $0.root + "/archived_sessions"] } + desktop
    }
    var codexRoots: [Root] { roots.filter { $0.provider == "Codex" } }

    private static func relative(_ path: String, to base: String) -> [Substring]? {
        if path == base { return [] }
        guard path.hasPrefix(base + "/") else { return nil }
        return path.dropFirst(base.count + 1).split(separator: "/", omittingEmptySubsequences: false)
    }
    private func root(of path: String) -> Root? { roots.first { path == $0.root || path.hasPrefix($0.root + "/") } }

    func classify(_ event: FileEvent) -> [FeedChange] {
        let path = event.path, flags = Int(event.flags)
        let dropped = kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
        if flags & kFSEventStreamEventFlagEventIdsWrapped != 0 { return roots.map { .rescan($0.id) } }
        if flags & dropped != 0 {
            if let root = root(of: path) { return [.rescan(root.id)] }
            if desktop.contains(where: { path == $0 || path.hasPrefix($0 + "/") }) { return [.path(path)] }
            return roots.map { .rescan($0.id) }
        }
        if flags & kFSEventStreamEventFlagRootChanged != 0 {
            // A watched folder itself appeared, moved or disappeared.
            if let root = root(of: path) { return [.rescan(root.id), .discover] }
            return [.path(path)]
        }
        let directory = flags & kFSEventStreamEventFlagItemIsDir != 0
        if let root = root(of: path) {
            if root.provider == "Claude" {
                if let parts = Self.relative(path, to: root.root + "/projects") {
                    switch parts.count {
                    case 0: return [.rescan(root.id)]
                    case 1: return [.path(path)]
                    case 2: return parts[1].hasSuffix(".jsonl") && !parts[1].hasPrefix("agent-") ? [.path(path)] : []
                    default: return parts.count >= 4 && parts[2] == "subagents" ? [.children(root.id + ":" + parts[1])] : []
                    }
                }
                if let parts = Self.relative(path, to: root.root + "/sessions"), parts.count == 1, parts[0].hasSuffix(".json") { return [.activity(root.id)] }
                return []
            }
            for folder in ["/sessions", "/archived_sessions"] {
                if let parts = Self.relative(path, to: root.root + folder) {
                    let name = parts.last ?? ""
                    return parts.isEmpty || directory || name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst") ? [.path(path)] : []
                }
            }
            return []
        }
        for base in desktop {
            guard let parts = Self.relative(path, to: base) else { continue }
            if parts.count == 3 { return parts[2].hasPrefix("local_") && parts[2].hasSuffix(".json") ? [.path(path)] : [] }
            return parts.count < 3 && (directory || parts.isEmpty) ? [.path(path)] : []
        }
        return []
    }
}

// The helper process, its watches and the request coalescer. Requests carry
// changed paths and profiles; one is in flight at a time, the first after a
// quiet spell goes at once, and later ones go at most four times a second.
@MainActor final class SessionFeed {
    enum Phase: Equatable { case stopped, starting, live, reconnecting }
    enum CatchUp: Equatable { case none, refresh, wake }
    static let minimumInterval = Duration.milliseconds(250)
    static let pathLimit = 4096
    // The helper refuses a request line over 1 MiB and exits.
    static let byteBudget = 900 * 1024
    // Each live status read runs `claude agents --json`; churn in the live
    // registry asks for one at most this often.
    static let activityInterval = Duration.seconds(1)

    private(set) var phase = Phase.stopped { didSet { if phase != oldValue { stateChanged?() } } }
    private(set) var catchUp = CatchUp.none { didSet { if catchUp != oldValue { stateChanged?() } } }
    private(set) var paths = SessionFeedPaths(sources: [])
    var snapshot: ((ImportResult) -> Void)?
    var changed: ((SessionFeedDiff) -> Void)?
    var activityDirty: ((Set<String>) -> Void)?
    var childrenDirty: ((Set<String>) -> Void)?
    var stateChanged: (() -> Void)?
    // The feed could not start; the store falls back to one plain scan.
    var unavailable: ((String) -> Void)?

    private let makeProcess: () throws -> Process
    private let makeEventSource: () -> FileEventSource
    private let identity = UUID()
    private var process: Process?
    private var input: ConversationInput?
    private var generation = UUID()
    private var reader: Task<Void, Never>?
    private var restart: Task<Void, Never>?
    private var delay = Duration.milliseconds(500)
    private var liveSince: ContinuousClock.Instant?
    private var lastActivity: ContinuousClock.Instant?
    private var reportedUnavailable = false
    private var events: FileEventSource?
    private var codexWatches: [String: CodexStoreWatch] = [:]
    private var profileWatch: ProfileFolderWatch?
    private var homes: [String] = []
    // Callbacks from replaced or stopped watches carry an old token.
    private var watchToken = UUID()
    private let watchQueue = DispatchQueue(label: "com.capybaracamp.session-feed.watch", qos: .utility)
    private var dirtyPaths = Set<String>(), dirtyCodex = Set<String>(), dirtyRescan = Set<String>(), dirtyDiscover = false
    private var dirtyCatchUp = false
    private var seq: Int64 = 0
    private(set) var inFlight: Int64?
    private var catchUpSeq: Int64?
    private var lastSent: ContinuousClock.Instant?
    private var sendTask: Task<Void, Never>?
    private var pendingActivity = Set<String>(), pendingChildren = Set<String>()
    private var notifyTask: Task<Void, Never>?

    init(makeProcess: @escaping () throws -> Process = { try Bridge.process("session-feed") },
         makeEventSource: @escaping () -> FileEventSource = { FSEventsSource() }) {
        self.makeProcess = makeProcess; self.makeEventSource = makeEventSource
    }
    var running: Bool { phase != .stopped }

    func start() {
        guard phase == .stopped else { return }
        phase = .starting
        launch()
    }
    // A manual refresh re-reads every profile and looks for new ones.
    func refresh() {
        guard phase == .live else { if phase == .reconnecting { restartNow() }; return }
        dirtyRescan.formUnion(paths.roots.map(\.id)); dirtyDiscover = true
        catchUp = .refresh; dirtyCatchUp = true
        scheduleSend()
    }
    // FSEvents and kqueue keep working across sleep; one rescan catches up
    // anything the stream coalesced while the Mac slept.
    func wake() {
        guard phase == .live else { return }
        dirtyRescan.formUnion(paths.roots.map(\.id))
        if catchUp == .none { catchUp = .wake }
        dirtyCatchUp = true
        scheduleSend()
    }
    func stop() {
        generation = UUID()
        reader?.cancel(); reader = nil; restart?.cancel(); restart = nil; sendTask?.cancel(); sendTask = nil; notifyTask?.cancel(); notifyTask = nil
        input?.close(); input = nil
        if let process, process.isRunning { process.terminate() }
        process = nil; Bridge.activeProcesses.removeValue(forKey: identity)
        stopWatches()
        inFlight = nil; catchUpSeq = nil; lastSent = nil; dirtyPaths = []; dirtyCodex = []; dirtyRescan = []; dirtyDiscover = false; dirtyCatchUp = false
        phase = .stopped; catchUp = .none
    }

    private func launch() {
        let token = UUID(); generation = token
        inFlight = nil; catchUpSeq = nil
        do {
            let p = try makeProcess(), output = Pipe(), stdin = Pipe()
            p.standardOutput = output; p.standardError = FileHandle.nullDevice; p.standardInput = stdin
            try p.run()
            process = p; input = ConversationInput(stdin.fileHandleForWriting); Bridge.activeProcesses[identity] = p
            reader = Task.detached { [weak self] in
                var buffer = Data(), message = ""
                var assembling: SessionFeedDiff?
                do {
                    while !Task.isCancelled {
                        let chunk = try await conversationChunk(output.fileHandleForReading, limit: 65536)
                        if chunk.isEmpty { break }
                        buffer.append(chunk)
                        while let end = buffer.firstIndex(of: 10) {
                            guard end - buffer.startIndex <= 2 * 1024 * 1024 else { throw CampError.message("The session feed exceeded its frame size") }
                            let line = Data(buffer[buffer.startIndex..<end]); buffer.removeSubrange(buffer.startIndex...end)
                            let frame = try JSONDecoder().decode(SessionFeedFrame.self, from: line)
                            if frame.type == "error" { message = frame.message ?? ""; throw CampError.message(message) }
                            guard ["snapshot", "diff"].contains(frame.type), let seq = frame.seq else { throw CampError.message("The session feed sent an unknown frame") }
                            // Large answers arrive in parts; join them here, off the main thread.
                            var diff = assembling ?? SessionFeedDiff(seq: seq)
                            guard diff.seq == seq, diff.upserts.count + (frame.upserts?.count ?? 0) <= 200_000 else { throw CampError.message("The session feed exceeded its size limit") }
                            diff.upserts += frame.upserts ?? []; diff.removed += frame.removed ?? []
                            if let status = frame.status { diff.status = status }
                            if frame.more == true { assembling = diff; continue }
                            assembling = nil
                            // A snapshot names its profiles; check its cards here, off the main thread.
                            let snapshot = frame.type == "snapshot"
                            let checked = snapshot && SessionFeed.valid(diff.upserts, allowed: Set((diff.status?.sources ?? []).map(\.id)))
                            await self?.receive(diff, snapshot: snapshot, checked: checked, token: token)
                        }
                        guard buffer.count <= 2 * 1024 * 1024 else { throw CampError.message("The session feed exceeded its frame size") }
                    }
                } catch { if message.isEmpty { message = error.localizedDescription } }
                try? stdin.fileHandleForWriting.close()
                if p.isRunning { p.terminate() }
                await blockingIO { p.waitUntilExit() }; try? output.fileHandleForReading.close()
                // Any exit is unexpected until stop() replaces this generation.
                await self?.ended(token, message: message)
            }
        } catch {
            ended(token, message: error.localizedDescription)
        }
    }

    // Every card belongs to a profile the feed reported and keeps its key shape.
    nonisolated static func valid(_ upserts: [CampSession], allowed: Set<String>) -> Bool {
        upserts.allSatisfy { allowed.contains($0.sourceID) && ["Codex", "Claude"].contains($0.provider) && $0.id == $0.sourceID + ":" + $0.sessionID && !$0.isCloud }
    }
    private func receive(_ diff: SessionFeedDiff, snapshot: Bool, checked: Bool, token: UUID) {
        guard generation == token else { return }
        let status = diff.status
        let allowed = Set((status?.sources ?? paths.roots.map { CampSource(id: $0.id, provider: $0.provider, root: $0.root, label: "", count: 0) }).map(\.id))
        guard checked || Self.valid(diff.upserts, allowed: allowed), !snapshot || status != nil && checked else {
            disconnect(); return
        }
        if snapshot {
            phase = .live; liveSince = .now; reportedUnavailable = false
            if let status { watch(status) }
            // Changes between the snapshot read and the watches starting.
            dirtyRescan.formUnion(paths.roots.map(\.id))
            self.snapshot?(ImportResult(sessions: diff.upserts, sources: status?.sources ?? [], errors: status?.errors ?? [], failedRoots: status?.failedRoots ?? []))
        } else {
            guard diff.seq == inFlight else { disconnect(); return }
            inFlight = nil
            if catchUpSeq == diff.seq { catchUpSeq = nil; catchUp = .none }
            if let status {
                let previous = Set(paths.roots.map(\.id))
                // A profile found by discovery was read before its watch existed,
                // and a restarted stream drops events the old one had not sent.
                let restarted = watch(status)
                dirtyRescan.formUnion(paths.roots.map(\.id).filter { restarted || !previous.contains($0) })
            }
            if !diff.isEmpty { changed?(diff) }
        }
        scheduleSend()
    }
    // A malformed or out-of-order answer ends this helper; it restarts.
    private func disconnect() {
        input?.close()
        if let process, process.isRunning { process.terminate() }
    }
    private func ended(_ token: UUID, message: String) {
        guard generation == token else { return }
        process = nil; input = nil; reader = nil; Bridge.activeProcesses.removeValue(forKey: identity)
        inFlight = nil; catchUpSeq = nil; sendTask?.cancel(); sendTask = nil
        if catchUp != .none { dirtyCatchUp = false; catchUp = .none }
        let started = phase == .live || phase == .reconnecting
        // A helper that crashes soon after each snapshot keeps backing off.
        if let since = liveSince, ContinuousClock.now - since > .seconds(60) { delay = .milliseconds(500) }
        liveSince = nil
        phase = .reconnecting
        if !started && !reportedUnavailable { reportedUnavailable = true; unavailable?(message) }
        let wait = delay
        delay = min(delay * 2, .seconds(10))
        restart = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self, self.generation == token else { return }
            self.restart = nil; self.launch()
        }
    }
    private func restartNow() {
        guard phase == .reconnecting, process == nil else { return }
        restart?.cancel(); restart = nil; launch()
    }

    // MARK: Watches

    @discardableResult private func watch(_ status: SessionFeedStatus) -> Bool {
        let next = SessionFeedPaths(sources: status.sources)
        let restarted = next != paths && events != nil
        if next != paths {
            paths = next
            let token = watchToken
            if events == nil { events = makeEventSource() }
            events?.start(paths: next.watched) { [weak self] batch in
                // Classify off the main thread; most events are subagent and
                // tool output that changes no card.
                var changes = Set<FeedChange>()
                for event in batch { changes.formUnion(next.classify(event)) }
                guard !changes.isEmpty else { return }
                Task { @MainActor in self?.apply(changes, token: token) }
            }
            let roots = Set(next.codexRoots.map(\.root))
            for (root, watcher) in codexWatches where !roots.contains(root) { watcher.stop(); codexWatches.removeValue(forKey: root) }
            for root in next.codexRoots where codexWatches[root.root] == nil {
                let id = root.id
                codexWatches[root.root] = CodexStoreWatch(root: root.root, queue: watchQueue) { [weak self] in
                    Task { @MainActor in self?.apply([.codex(id)], token: token) }
                }
            }
        }
        if status.homes != homes {
            homes = status.homes
            profileWatch?.stop()
            let token = watchToken
            profileWatch = ProfileFolderWatch(homes: homes, queue: watchQueue) { [weak self] in
                Task { @MainActor in self?.apply([.discover], token: token) }
            }
        }
        return restarted
    }
    private func stopWatches() {
        watchToken = UUID()
        events?.stop(); events = nil
        codexWatches.values.forEach { $0.stop() }; codexWatches = [:]
        profileWatch?.stop(); profileWatch = nil
        paths = SessionFeedPaths(sources: []); homes = []
    }
    // Every watch callback lands here; tests call it directly.
    func apply(_ changes: Set<FeedChange>, token: UUID? = nil) {
        if let token, token != watchToken { return }
        guard phase == .live || phase == .starting else { return }
        for change in changes {
            switch change {
            case .path(let path): dirtyPaths.insert(path)
            case .rescan(let id): dirtyRescan.insert(id)
            case .codex(let id): dirtyCodex.insert(id)
            case .discover: dirtyDiscover = true
            case .activity(let id): pendingActivity.insert(id)
            case .children(let id): pendingChildren.insert(id)
            }
        }
        if !pendingActivity.isEmpty || !pendingChildren.isEmpty { scheduleNotify() }
        scheduleSend()
    }
    // Live registry and subagent changes go to the store, debounced, without
    // a helper request.
    private func scheduleNotify() {
        guard notifyTask == nil else { return }
        var wait = Duration.milliseconds(250)
        if !pendingActivity.isEmpty, let lastActivity { wait = max(wait, lastActivity + Self.activityInterval - .now) }
        notifyTask = Task { [weak self, wait] in
            try? await Task.sleep(for: wait)
            guard let self, !Task.isCancelled else { return }
            self.notifyTask = nil
            let activity = self.pendingActivity, children = self.pendingChildren
            self.pendingActivity = []; self.pendingChildren = []
            if !activity.isEmpty { self.lastActivity = .now; self.activityDirty?(activity) }
            if !children.isEmpty { self.childrenDirty?(children) }
        }
    }

    // MARK: Requests

    private var hasDirty: Bool { !dirtyPaths.isEmpty || !dirtyCodex.isEmpty || !dirtyRescan.isEmpty || dirtyDiscover }
    private func scheduleSend() {
        guard phase == .live, inFlight == nil, hasDirty, sendTask == nil else { return }
        let now = ContinuousClock.now
        let due = lastSent.map { max(now, $0 + Self.minimumInterval) } ?? now
        if due <= now { send(); return }
        sendTask = Task { [weak self] in
            try? await Task.sleep(until: due, clock: .continuous)
            guard let self, !Task.isCancelled else { return }
            self.sendTask = nil; self.scheduleSend()
        }
    }
    private func send() {
        guard let input else { return }
        var paths = dirtyPaths.sorted()
        var bytes = 0
        let fits = paths.firstIndex { bytes += $0.utf8.count + 3; return bytes > Self.byteBudget }.map { min($0, Self.pathLimit) } ?? min(paths.count, Self.pathLimit)
        if paths.count > fits {
            // Too many paths for one request: re-read their profiles instead.
            for path in paths[fits...] {
                if let root = self.paths.roots.first(where: { path.hasPrefix($0.root + "/") }) { dirtyRescan.insert(root.id) }
                else { dirtyRescan.formUnion(self.paths.roots.map(\.id)) }
            }
            paths = Array(paths.prefix(fits))
        }
        seq += 1
        let request: [String: Any] = ["type": "changed", "seq": seq, "paths": paths, "codex": dirtyCodex.subtracting(dirtyRescan).sorted(),
                                      "rescan": dirtyRescan.sorted(), "discover": dirtyDiscover]
        dirtyPaths = []; dirtyCodex = []; dirtyRescan = []; dirtyDiscover = false
        if dirtyCatchUp { catchUpSeq = seq; dirtyCatchUp = false }
        inFlight = seq; lastSent = .now
        guard var data = try? JSONSerialization.data(withJSONObject: request) else { return }
        data.append(10)
        // A failed write closes the helper's input; its exit restarts the feed.
        Task { [weak self] in do { try await input.write(data) } catch { self?.disconnect() } }
    }
}

extension CampSession {
    // True when a resent card differs at most in its time, which moves the
    // card but changes nothing written on it.
    func onlyTimeMoved(from old: CampSession) -> Bool {
        id == old.id && title == old.title && cwd == old.cwd && path == old.path && archived == old.archived && model == old.model &&
            effort == old.effort && speed == old.speed && ultracode == old.ultracode && sourceLabel == old.sourceLabel && accountID == old.accountID && backend == old.backend
    }
}

// Diffs received since the last board update, newest value per card.
struct SessionFeedBatch: Sendable {
    var upserts: [String: CampSession] = [:]
    var removed: Set<String> = []
    var status: SessionFeedStatus?
    var structural = false
    var isEmpty: Bool { upserts.isEmpty && removed.isEmpty && status == nil }

    @MainActor mutating func add(_ diff: SessionFeedDiff, overlay: [String: CampSession], current: (String) -> CampSession?) {
        for var session in diff.upserts {
            if let live = overlay[session.id] {
                session.title = live.title; session.model = live.model; session.effort = live.effort; session.speed = live.speed; session.ultracode = live.ultracode
            }
            // A read that found no settings keeps the ones already on the card.
            let old = current(session.id)
            if let old { session = session.keepingSettings(of: old) }
            removed.remove(session.id)
            if !structural { structural = old.map { !session.onlyTimeMoved(from: $0) } ?? true }
            upserts[session.id] = session
        }
        for id in diff.removed { upserts.removeValue(forKey: id); removed.insert(id); structural = true }
        if let status = diff.status { self.status = status; structural = true }
    }
}

enum SessionFeedMerge {
    struct Result: Sendable {
        var sessions: [CampSession]
        var index: [String: Int]
        var removed: [CampSession]
        var added: Bool
        var changed: Bool
        // Removals skipped because the card was kept; the store sends them
        // again once it no longer is, since the helper never resends one.
        var kept: [String] = []
    }
    static func newestFirst(_ a: CampSession, _ b: CampSession) -> Bool { a.updated != b.updated ? a.updated > b.updated : a.id < b.id }
    static func index(_ sessions: [CampSession]) -> [String: Int] {
        Dictionary(sessions.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
    }
    // Applies one batch to the board's cards. Removal keeps the open chat,
    // running conversations, plans, cloud cards and cards of failed profiles,
    // the same rule as a full import.
    static func apply(_ batch: SessionFeedBatch, to base: [CampSession], keep: Set<String>, failedRoots: Set<String>) -> Result {
        var next = base, positions = index(base)
        var removed: [CampSession] = [], kept: [String] = [], drop = Set<Int>(), reorder = false, added = false, changed = false
        for id in batch.removed {
            guard let position = positions[id] else { continue }
            let session = next[position]
            guard !session.isCloud, !session.isPlan else { continue }
            guard !keep.contains(id), !failedRoots.contains(session.root) else { kept.append(id); continue }
            drop.insert(position); removed.append(session)
        }
        for session in batch.upserts.values {
            if let position = positions[session.id] {
                guard next[position] != session else { continue }
                if next[position].updated != session.updated { reorder = true }
                next[position] = session; changed = true
            } else {
                next.append(session); added = true; reorder = true; changed = true
            }
        }
        if !drop.isEmpty {
            next = next.enumerated().compactMap { drop.contains($0.offset) ? nil : $0.element }
            changed = true
        }
        if reorder { next.sort(by: newestFirst) }
        if reorder || !drop.isEmpty { positions = index(next) }
        return Result(sessions: next, index: positions, removed: removed, added: added, changed: changed, kept: kept)
    }
}
