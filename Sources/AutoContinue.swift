import Foundation

// One rate-limit window as the helper reports it. Session windows last up to a
// day, weekly ones a week, and a model window is one model's own bucket.
// usedPercent starts at 0 and can pass 100.
struct UsageWindow: Codable, Equatable, Sendable {
    var kind: String
    var usedPercent: Double
    var windowMinutes: Int? = nil
    var resetsAt: Double? = nil
    var name: String? = nil
}

// The helper's limit event: the turn ended because the account reached a
// limit. Only session, weekly and model limits come with a reset time.
struct UsageLimit: Codable, Equatable, Sendable {
    static let kinds = ["session", "weekly", "model", "credits", "quota", "plan", "unknown"]
    var provider: String
    var kind: String
    var resetsAt: Double? = nil
    var message: String = ""
    var source: String = ""
    var valid: Bool {
        ["Codex", "Claude"].contains(provider) && Self.kinds.contains(kind) && message.utf8.count <= 1024 &&
            resetsAt.map { $0.isFinite && $0 > 0 } ?? true
    }
}

// A live usage meter from a running turn.
struct UsageMeter: Codable, Equatable, Sendable {
    var windows: [UsageWindow]
    var blocked = false
    var warning = false
}

// A profile's account as profile-usage read it. No probe reads a token.
struct ProfileUsage: Codable, Equatable, Sendable {
    var provider: String
    var root: String
    var sourceID: String
    var signedIn = false
    var auth = "none"
    var accountKey: String? = nil
    var email: String? = nil
    var plan: String? = nil
    var usageAllowed: Bool? = nil
    var blocked = false
    var resetsAt: Double? = nil
    var windows: [UsageWindow] = []
    var usageSource = "none"
    var checkedAt: Double = 0
    var error: String? = nil
    // Only subscription logins take part; API keys and model providers don't.
    var subscription: Bool { auth == "chatgpt" || auth == "claude.ai" }
}

// Why a profile can't take a turn now, and when that ends; nil is unknown.
struct AccountBlock: Codable, Equatable, Sendable {
    var kind: String
    var resetsAt: Double?
}

// One continuation of a session on another account, kept in
// session-moves.json. A move is planned before the helper copies the
// session, moved once the copy is fenced, and committed once Camp's own
// records follow the new session key.
struct SessionMove: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var from: String
    var to: String
    var provider: String
    var sessionID: String
    var fromRoot: String
    var toRoot: String
    var fromLabel: String
    var toLabel: String
    var toSourceID: String
    var kind: String
    var resetsAt: Double?
    var phase = "planned"
    var attemptID: String?
    var queueID: String?
    var recorded = false
    var hadOutput = false
    // The attempt id of the prompt Camp sent on the new account; the chat
    // draws the move's divider just before it.
    var continuationID: String?
    var stripped = false
    var error: String?
    var created: Double
}

struct SessionMoveRequest: Encodable, Equatable, Sendable {
    struct From: Encodable, Equatable, Sendable { var provider: String; var root: String; var sessionID: String }
    struct To: Encodable, Equatable, Sendable { var root: String }
    var moveID: String
    var attemptID: String?
    var from: From
    var to: To
    var stripEncrypted = false
}

struct SessionMoveReceipt: Decodable, Equatable, Sendable {
    struct End: Decodable, Equatable, Sendable { var id: String; var sourceID: String; var root: String; var path: String? }
    struct File: Decodable, Equatable, Sendable { var path: String; var bytes: Int64; var mode: String }
    var moveID: String
    var provider: String
    var sessionID: String
    var from: End
    var to: End
    var files: [File]
    var children: [String]
    var attemptRecorded: Bool
    var attemptHadOutput: Bool
    var strippedItems: Int
}

// Auto-continue's settings and what Camp knows about each local account.
// Limits Camp saw and sessions waiting for a reset survive a relaunch; usage
// read from the accounts is refreshed instead.
@MainActor final class AutoContinue: ObservableObject {
    struct AccountLimit: Codable, Equatable, Sendable {
        var kind: String
        var resetsAt: Double?
        var at: Double
    }
    struct Saved: Codable, Equatable {
        var version = 1
        var enabled = true
        // Source IDs per provider, tried first to last.
        var order: [String: [String]] = [:]
        var excluded: [String] = []
        var limits: [String: AccountLimit] = [:]
        // Sessions waiting for an account, with the first reset (0 when unknown).
        var waiting: [String: Double] = [:]
    }
    struct Meter: Equatable { var meter: UsageMeter; var at: Double }
    private struct SavedMoves: Codable { var version = 1; var moves: [SessionMove] = [] }

    @Published private(set) var saved = Saved()
    @Published private(set) var usage: [String: ProfileUsage] = [:]
    @Published private(set) var meters: [String: Meter] = [:]
    @Published private(set) var moves: [SessionMove] = []
    @Published private(set) var checking = false
    @Published private(set) var checkedAt: Date?
    @Published var error = ""
    var clock: () -> Date = Date.init
    var usageReader: (([CampSource]) async throws -> [ProfileUsage])?
    private let file: URL
    private let movesFile: URL
    static let checkInterval: TimeInterval = 600

    init(directory: URL) {
        file = directory.appendingPathComponent("auto-continue.json")
        movesFile = directory.appendingPathComponent("session-moves.json")
        if let data = Self.read(file, limit: 1 << 20) {
            if let value = try? JSONDecoder().decode(Saved.self, from: data), value.version == 1 { saved = value }
            else { error = "Auto-continue settings could not be read. Camp uses the defaults" }
        }
        if let data = Self.read(movesFile, limit: 16 << 20) {
            if let value = try? JSONDecoder().decode(SavedMoves.self, from: data), value.version == 1 { moves = value.moves }
            else { error = "Camp couldn't read its record of moved sessions" }
        }
    }
    private static func read(_ url: URL, limit: Int) -> Data? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else { return nil }
        guard size.intValue <= limit else { return Data() }
        return try? Data(contentsOf: url)
    }
    private func write(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private func update(_ change: (inout Saved) -> Void) {
        var next = saved; change(&next)
        guard next != saved else { return }
        do { try write(JSONEncoder().encode(next), to: file); saved = next }
        catch { self.error = "Auto-continue settings could not be saved" }
    }

    var enabled: Bool { saved.enabled }
    var waiting: [String: Double] { saved.waiting }
    func setEnabled(_ value: Bool) { update { $0.enabled = value } }
    func included(_ sourceID: String) -> Bool { !saved.excluded.contains(sourceID) }
    func setIncluded(_ sourceID: String, _ value: Bool) {
        update { saved in
            saved.excluded.removeAll { $0 == sourceID }
            if !value { saved.excluded.append(sourceID) }
        }
    }
    // A provider's local profiles that can take part, in the chosen order.
    // Model provider profiles never do: their models differ.
    func ordered(_ provider: String, _ sources: [CampSource]) -> [CampSource] {
        let order = saved.order[provider] ?? []
        let rank = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: { first, _ in first })
        return sources.filter { $0.provider == provider && $0.backend == nil }
            .sorted { (rank[$0.id] ?? Int.max, $0.label, $0.id) < (rank[$1.id] ?? Int.max, $1.label, $1.id) }
    }
    // Moves a profile to a place in its provider's list.
    func reorder(_ sourceID: String, to index: Int, provider: String, sources: [CampSource]) {
        var ids = ordered(provider, sources).map(\.id)
        guard let current = ids.firstIndex(of: sourceID) else { return }
        ids.remove(at: current)
        ids.insert(sourceID, at: min(max(0, index), ids.count))
        update { $0.order[provider] = ids }
    }

    func record(_ limit: UsageLimit, sourceID: String) {
        let at = clock().timeIntervalSince1970
        update { $0.limits[sourceID] = AccountLimit(kind: limit.kind, resetsAt: limit.resetsAt, at: at) }
    }
    func record(_ meter: UsageMeter, sourceID: String) { meters[sourceID] = Meter(meter: meter, at: clock().timeIntervalSince1970) }
    func wait(_ sessionID: String, until reset: Double?) { update { $0.waiting[sessionID] = reset ?? 0 } }
    func stopWaiting(_ sessionID: String) { update { $0.waiting[sessionID] = nil } }
    func rekeyWaiting(from: String, to: String) {
        guard let value = saved.waiting[from] else { return }
        update { $0.waiting[from] = nil; $0.waiting[to] = value }
    }

    // A session or weekly window at 100% blocks the account; a model's own
    // window doesn't.
    static func block(_ windows: [UsageWindow], blocked: Bool, resetsAt: Double?) -> AccountBlock? {
        let full = windows.filter { ["session", "weekly"].contains($0.kind) && $0.usedPercent >= 100 }
        guard blocked || !full.isEmpty else { return nil }
        let reset = full.compactMap(\.resetsAt).max() ?? resetsAt
        return AccountBlock(kind: full.contains { $0.kind == "weekly" } ? "weekly" : full.isEmpty ? "unknown" : "session", resetsAt: reset)
    }
    // The newest thing Camp learned about this profile decides: a usage
    // check, a live meter or a limit, which wins a tie. A block ends at its
    // reset time.
    func ownBlock(_ sourceID: String) -> AccountBlock? {
        var latest: (at: Double, block: AccountBlock?)?
        func consider(_ at: Double, _ block: AccountBlock?) { if latest == nil || at >= latest!.at { latest = (at, block) } }
        if let value = usage[sourceID], value.checkedAt > 0, value.usageSource != "none" || value.usageAllowed != nil {
            consider(value.checkedAt, Self.block(value.windows, blocked: value.blocked || value.usageAllowed == false, resetsAt: value.resetsAt))
        }
        if let live = meters[sourceID] { consider(live.at, Self.block(live.meter.windows, blocked: live.meter.blocked, resetsAt: nil)) }
        if let limit = saved.limits[sourceID] { consider(limit.at, AccountBlock(kind: limit.kind, resetsAt: limit.resetsAt)) }
        guard let block = latest?.block else { return nil }
        if let reset = block.resetsAt, reset <= clock().timeIntervalSince1970 { return nil }
        return block
    }
    // Profiles on one account share its limits.
    func block(_ sourceID: String, sources: [CampSource]) -> AccountBlock? {
        if let own = ownBlock(sourceID) { return own }
        guard let key = usage[sourceID]?.accountKey else { return nil }
        for source in sources where source.id != sourceID && usage[source.id]?.accountKey == key {
            if let shared = ownBlock(source.id) { return shared }
        }
        return nil
    }
    // Signed-out profiles and API-key logins don't take part. A profile
    // Camp hasn't checked yet is tried.
    func participates(_ source: CampSource) -> Bool {
        guard source.backend == nil, included(source.id) else { return false }
        guard let value = usage[source.id], value.checkedAt > 0, value.error == nil || value.signedIn else { return true }
        return value.signedIn && value.subscription
    }
    // The next profile to continue on: same provider, another account, not
    // blocked; a free one first, else the first busy one to queue on.
    func target(from source: CampSource, sources: [CampSource], busy: (CampSource) -> Bool) -> CampSource? {
        let key = usage[source.id]?.accountKey
        let candidates = ordered(source.provider, sources).filter { candidate in
            candidate.id != source.id && participates(candidate) && block(candidate.id, sources: sources) == nil &&
                (key == nil || usage[candidate.id]?.accountKey != key)
        }
        return candidates.first { !busy($0) } ?? candidates.first
    }
    // When the first of a provider's blocked accounts frees up.
    func firstReset(_ provider: String, sources: [CampSource]) -> Double? {
        ordered(provider, sources).filter(participates).compactMap { block($0.id, sources: sources)?.resetsAt }.min()
    }
    func anyFree(_ provider: String, sources: [CampSource]) -> Bool {
        ordered(provider, sources).contains { participates($0) && block($0.id, sources: sources) == nil }
    }

    var stale: Bool { checkedAt.map { clock().timeIntervalSince($0) > Self.checkInterval } ?? true }
    // Reads every local subscription profile's account and usage, with no
    // model request.
    func refresh(_ sources: [CampSource]) async {
        let profiles = Array(sources.filter { $0.backend == nil && ["Codex", "Claude"].contains($0.provider) }.prefix(32))
        guard !profiles.isEmpty, !checking else { return }
        checking = true; defer { checking = false }
        do {
            let values: [ProfileUsage]
            if let usageReader { values = try await usageReader(profiles) }
            else {
                struct Result: Decodable { var profiles: [ProfileUsage] }
                let input = try JSONSerialization.data(withJSONObject: ["profiles": profiles.map { ["provider": $0.provider, "root": $0.root] }])
                values = try JSONDecoder().decode(Result.self, from: await Bridge.call("profile-usage", input: input)).profiles
            }
            let wanted = Set(profiles.map(\.id))
            for value in values where wanted.contains(value.sourceID) { usage[value.sourceID] = value }
            checkedAt = clock(); error = ""
        } catch { self.error = "Camp couldn't check the accounts: " + error.localizedDescription }
    }

    func save(_ move: SessionMove) throws {
        var next = moves
        if let index = next.firstIndex(where: { $0.id == move.id }) { next[index] = move } else { next.append(move) }
        // Committed moves keep superseded cards hidden, so the newest stay.
        if next.count > 5000 { next.removeFirst(next.count - 5000) }
        try write(JSONEncoder().encode(SavedMoves(moves: next)), to: movesFile)
        moves = next
    }
    // Committed moves leave their source behind: those cards are hidden, and
    // the newest copy of each chain is kept on the board.
    func moveIndex() -> (away: Set<String>, current: Set<String>) {
        var away = Set<String>(), current = Set<String>()
        for move in moves where move.phase == "committed" {
            away.remove(move.to); current.remove(move.from)
            away.insert(move.from); current.insert(move.to)
        }
        return (away, current)
    }
    // The committed moves that led to this session, oldest first.
    func chain(to sessionID: String) -> [SessionMove] {
        var result: [SessionMove] = [], current = sessionID, seen = Set<String>()
        while let move = moves.last(where: { $0.phase == "committed" && $0.to == current && !seen.contains($0.id) }) {
            result.insert(move, at: 0); seen.insert(move.id); current = move.from
        }
        return result
    }

    static func limitName(_ kind: String) -> String {
        switch kind {
        case "session": return "Session limit"
        case "weekly": return "Weekly limit"
        case "model": return "Model limit"
        case "credits": return "Credit limit"
        case "quota": return "Quota limit"
        case "plan": return "Plan limit"
        default: return "Usage limit"
        }
    }
    // A time today, otherwise the date too.
    static func resetText(_ epoch: Double, now: Date, calendar: Calendar = .current) -> String {
        let date = Date(timeIntervalSince1970: epoch)
        if calendar.isDate(date, inSameDayAs: now) { return date.formatted(date: .omitted, time: .shortened) }
        return date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }
    // "Weekly limit on .codex until Oct 28, 5:53 PM. Continued on .codex-pipeline"
    static func dividerText(_ move: SessionMove) -> String {
        var text = limitName(move.kind) + " on " + move.fromLabel
        if let reset = move.resetsAt { text += " until " + resetText(reset, now: Date(timeIntervalSince1970: move.created)) }
        return text + ". Continued on " + move.toLabel
    }
    func waitingText(_ provider: String, reset: Double?) -> String {
        let all = "Every \(provider) account is at its limit"
        guard let reset, reset > 0 else { return all }
        return all + ". The first one resets at " + Self.resetText(reset, now: clock())
    }
}
