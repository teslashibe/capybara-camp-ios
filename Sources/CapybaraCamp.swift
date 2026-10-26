import SwiftUI
import AppKit
import Darwin
import UniformTypeIdentifiers

struct CampSession: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let sessionID: String
    let provider: String
    let sourceID: String
    let sourceLabel: String
    let root: String
    var title: String
    let cwd: String
    let updated: Double
    let path: String
    let accountID: String
    let archived: Bool
    var model: String = ""
    var effort: String? = nil
    var speed: String? = nil
    // Claude's session-wide Ultracode mode; it runs at the session's effort.
    var ultracode: Bool? = nil
    // Set by the helper for a Camp-managed model provider profile.
    var backend: ModelProviderBackend? = nil
    var project: String { URL(fileURLWithPath: cwd).lastPathComponent }
    // A read that found nothing keeps what an earlier read found. Ultracode
    // modifies effort, so a read with an effort settles it.
    func keepingSettings(of old: CampSession) -> CampSession {
        var s = self
        if s.model.isEmpty { s.model = old.model }
        if (s.effort ?? "").isEmpty {
            s.effort = old.effort
            if s.ultracode != true { s.ultracode = old.ultracode }
        }
        if (s.speed ?? "").isEmpty { s.speed = old.speed }
        return s
    }
    var isSharedPlan: Bool { id.hasPrefix("camp-plan:") || id.hasPrefix("camp-plan-draft:") }
    var isCloud: Bool { (id.hasPrefix("camp:") || isSharedPlan) && root.isEmpty }
    var isPlan: Bool { id.hasPrefix("plan:") || isSharedPlan }
}
struct CampSource: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let provider: String
    let root: String
    let label: String
    let count: Int
    var backend: ModelProviderBackend? = nil
}
// Errors keep the warm banner; successes and notices use Camp's green.
enum CampBannerTone: Equatable { case success, info, error }
struct CampBannerAction {
    let message: String
    let title: String
    let perform: () -> Void
}
// What the sidebar status card says about reading local profiles.
struct LocalSyncHealth: Equatable {
    enum State: Equatable { case ok, syncing, paused, problem }
    var state: State
    var title: String
    var detail: String
}
struct ImportResult: Codable { let sessions: [CampSession]; let sources: [CampSource]; let errors: [String]; var failedRoots: [String]? = nil }
struct ChildSession: Codable, Identifiable, Equatable {
    let id: String
    let sessionID: String
    let name: String
    let phase: String
    let workflow: String
    let status: String
    let model: String
    let path: String
    let updated: Double
}
struct LiveState: Codable, Equatable {
    let id: String
    let sourceID: String
    var state: String
    let model: String
    let children: [ChildSession]
    let owner: String
    let pid: Int
    var effort: String? = nil
    var speed: String? = nil
    var ultracode: Bool? = nil
}
struct ReportedModelSettings: Equatable {
    var model: String? = nil
    var effort: String? = nil
    var speed: String? = nil
    var ultracode: Bool? = nil
}
struct ModelOption: Codable, Identifiable, Equatable {
    let id: String
    let label: String
    var efforts: [String] = []
    var speeds: [String] = ["standard"]
    var defaultEffort: String = ""
    var showInPicker = true
}
// Camp's next-reply choice. An empty value sends no override: a resumed session
// keeps its own setting and a new planning thread uses the profile's default.
struct ModelTuning: Codable, Equatable {
    var effort = ""
    var speed = ""
}
// model-tuning.json. Before version 2 every untouched choice was saved with
// speed "standard", which turned Fast and Ultra Fast sessions to Standard.
struct SavedModelTuning: Codable {
    static let version = 2
    var version = SavedModelTuning.version
    var choices: [String: [String: ModelTuning]]
    static func decode(_ data: Data) -> [String: [String: ModelTuning]]? {
        let decoder = JSONDecoder()
        if let saved = try? decoder.decode(SavedModelTuning.self, from: data), saved.version == version { return saved.choices }
        guard let old = try? decoder.decode([String: [String: ModelTuning]].self, from: data) else { return nil }
        return old.mapValues { $0.mapValues { var tuning = $0; if tuning.speed == "standard" { tuning.speed = "" }; return tuning } }
    }
}
struct ActivityResult: Codable {
    let activity: [LiveState]
    let sessions: [CampSession]
    let models: [String: [ModelOption]]
    let errors: [String: String]
}
struct ChildrenResult: Codable { let children: [ChildSession] }
struct Message: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let role: String
    let text: String
    var model: String? = nil
    var effort: String? = nil
    var speed: String? = nil
    var attachments: [TranscriptAttachment]? = nil
    // The attempt id Camp sent with a Codex prompt; a Claude prompt's id is it.
    var clientID: String? = nil
    // Display name of a teammate who wrote this prompt; nil means it is yours.
    // Not encoded: it never reaches the helper, the model or saved history.
    var author: String? = nil
    private enum CodingKeys: String, CodingKey { case id, role, text, model, effort, speed, attachments, clientID }
    // Context provenance covers exactly the text supplied to the model.
    var contextMessage: Message { Message(id: id, role: role, text: text) }
    // A prompt Camp wrote to continue on another account, named as Camp's.
    var sentByCamp: Message { var message = self; message.author = "Camp"; return message }
    var settingsDescription: String? {
        guard role == "assistant" else { return nil }
        var parts: [String] = []
        if let model, !model.isEmpty, model.utf8.count <= 200, !model.contains(where: { $0.isNewline || $0.asciiValue == 0 }) { parts.append(model) }
        if let effort, ["none", "minimal", "low", "medium", "high", "xhigh", "max", "ultra"].contains(effort) { parts.append(ModelSettingsMenu.effortText(effort)) }
        if let speed, ["standard", "fast", "ultrafast"].contains(speed) { parts.append(ModelMenu.speedName(speed)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
struct QueuedPrompt: Codable, Identifiable {
    let id: String
    // Follows the session when it continues on another account.
    var sessionID: String
    let text: String
    let model: String
    let effort: String
    let speed: String
    // waiting, sending, running, needsReview, or moving while Camp finds an
    // account for it.
    var state = "waiting"
    var sources: [SessionReference]? = nil
    var permissionRevision: String? = nil
    // Set when the prompt must go out with the attempt id it already had.
    var attemptID: String? = nil
    // Runs on its own: its turn was sent while the queue was off, so the
    // prompts after it still wait for Resume queue.
    var alone: Bool? = nil
    // Camp wrote this prompt to continue on another account.
    var byCamp: Bool? = nil
    // Why the prompt stopped, such as a move that failed.
    var problem: String? = nil
}
struct Transcript: Codable { let messages: [Message]; let total: Int }
enum Stage: String, CaseIterable, Codable {
    case ready = "Ready", progress = "In progress", attention = "Needs you", done = "Done"
    // People choose Ready or Done; In progress and Needs you follow the session.
    static let manual: [Stage] = [.ready, .done]
    var color: Color {
        switch self { case .ready: return Color(hex: 0x91856F); case .progress: return Color(hex: 0x62816B); case .attention: return Color(hex: 0xC18549); case .done: return Color(hex: 0x77969C) }
    }
}
// Why a card can't move to a board column. The card's menus, the chat's
// column menu and drag and drop all ask the same question.
enum StageMoveBlock: Equatable {
    case planning, current, running, automatic
    // What a column says while a card it won't take is dragged over it.
    var reason: String? {
        switch self {
        case .planning: return "Plans move as their planning runs"
        case .current: return nil
        case .running: return "Status updates automatically while a turn runs"
        case .automatic: return "Sessions move here on their own"
        }
    }
    static func check(from current: Stage, to stage: Stage, choosable: Bool, locked: Bool) -> StageMoveBlock? {
        if !choosable { return .planning }
        if stage == current { return .current }
        if locked { return .running }
        return Stage.manual.contains(stage) ? nil : .automatic
    }
}
private struct SessionStateSnapshot {
    let running: Set<String>
    let waiting: Set<String>
    let activity: [String: LiveState]
    let remote: [String: CloudSession]
    let requests: Set<String>
    let stages: [String: Stage]
    func busy(_ session: CampSession) -> Bool {
        if running.contains(session.id) { return true }
        if let shared = remote[session.id] { return shared.state == "running" || requests.contains(shared.id) }
        return activity[session.id]?.state == "running"
    }
    func stage(_ session: CampSession) -> Stage {
        if waiting.contains(session.id) || remote[session.id]?.state == "waiting" { return .attention }
        if busy(session) { return .progress }
        if let live = activity[session.id], ["waiting", "unknown"].contains(live.state) { return .attention }
        return stages[session.id] ?? (session.archived ? .done : .ready)
    }
}
enum CampError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let value) = self { return value }; return nil }
}
// Camp's palette as hex so tests can check contrast. Muted and warning text
// stay at WCAG AA (4.5:1) or better on cream, white, the sidebar and the
// green-tinted selected rows.
enum CampPalette {
    static let cream: UInt32 = 0xF7F5EE
    static let sidebar: UInt32 = 0xEFEEE6
    static let ink: UInt32 = 0x30392F
    static let green: UInt32 = 0x4B6753
    static let muted: UInt32 = 0x5F6258
    // Errors and warnings: a burnt orange dark enough for small text.
    static let warning: UInt32 = 0x9A4A1F
}
let campCream = Color(hex: CampPalette.cream)
let campInk = Color(hex: CampPalette.ink)
let campGreen = Color(hex: CampPalette.green)
let campMuted = Color(hex: CampPalette.muted)
let campWarning = Color(hex: CampPalette.warning)
extension Color {
    init(hex: UInt32) { self.init(red: Double((hex >> 16) & 255)/255, green: Double((hex >> 8) & 255)/255, blue: Double(hex & 255)/255) }
}

enum Bridge {
    static var activeProcesses: [UUID: Process] = [:]
    static let support: URL = {
        if let path = ProcessInfo.processInfo.environment["CAPY_SUPPORT"], path.hasPrefix("/") { return URL(fileURLWithPath: path) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Capybara Camp")
    }()
    static func process(_ action: String) throws -> Process {
        guard ["discover", "scan", "transcript", "transcript-attachment", "export-page", "add-source", "children", "child-history-catalog", "child-export-page", "child-transcript-attachment", "activity", "permissions", "execution-context", "codex-activity-watch", "session-feed", "conversation", "transfer-source", "transfer-fences", "transfer-resolve", "transfer-changes", "transfer-capture", "transfer-review", "transfer-stage", "transfer-install", "transfer-checkout", "provider-profiles", "provider-save", "provider-check", "provider-models", "provider-remove", "profile-usage", "session-move"].contains(action) else {
            throw CampError.message("Unsupported local session action")
        }
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/camp-local")
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw CampError.message("The bundled Go session helper is missing. Rebuild the app.") }
        let p = Process()
        p.executableURL = helper; p.arguments = [action]
        return p
    }
    static func call(_ action: String, input: Data = Data()) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            let p = try process(action), out = Pipe(), err = Pipe(), stdin = Pipe()
            p.standardOutput = out; p.standardError = err; p.standardInput = stdin
            async let errors = blockingIO { err.fileHandleForReading.readDataToEndOfFile() }
            // Launched here, off the main thread, so the same call must wait for it.
            let data = try await blockingIO {
                do { try p.run() } catch { try? err.fileHandleForWriting.close(); throw error }
                stdin.fileHandleForWriting.write(input); try? stdin.fileHandleForWriting.close()
                let data = out.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit(); return data
            }
            let errorData = await errors
            guard p.terminationStatus == 0 else {
                let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                throw CampError.message(raw?["message"] as? String ?? String(data: errorData.suffix(4000), encoding: .utf8) ?? "Could not read the local session store")
            }
            return data
        }.value
    }
}

// Watch only the open transcript and its database/journal locations. Parent
// directories keep the watch alive when a CLI replaces a file or rotates a WAL.
final class TranscriptWatch {
    private var paths: [String] = []
    private var streams: [DispatchSourceFileSystemObject] = []
    private var delivery: DispatchWorkItem?
    private var changed: (() -> Void)?

    func observe(_ paths: [String], changed: @escaping () -> Void) {
        guard self.paths != paths else { return }
        stop()
        self.paths = paths; self.changed = changed
        install()
    }
    private func install() {
        streams.forEach { $0.cancel() }; streams = []
        for path in paths {
            let descriptor = Darwin.open(path, O_EVTONLY)
            guard descriptor >= 0 else { continue }
            let stream = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                eventMask: [.write, .extend, .rename, .delete, .attrib, .revoke], queue: .main)
            stream.setEventHandler { [weak self] in self?.schedule() }
            stream.setCancelHandler { Darwin.close(descriptor) }
            streams.append(stream); stream.resume()
        }
    }
    private func schedule() {
        guard delivery == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.delivery = nil
            self.install()
            self.changed?()
        }
        delivery = item
        // Coalesce one burst of filesystem writes, without a polling interval.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(30), execute: item)
    }
    func stop() {
        delivery?.cancel(); delivery = nil
        streams.forEach { $0.cancel() }; streams = []
        paths = []; changed = nil
    }
    deinit { stop() }
}

@MainActor final class CampStore: ObservableObject {
    let onboarding: CampOnboarding
    let executionDefaults: ExecutionDefaults
    let cloud: CampConnection
    let sharing: CampSharing
    let mentions: SessionMentions
    let planning: LocalPlanning
    let notifications: CampNotifications
    let sharedPlanning: CampPlanning
    let planPromotion: CampPlanPromotion
    let modelProviders: ModelProviders
    @Published var notificationSheet = false
    // Why the notification just clicked in the drawer could not open.
    @Published var notificationProblem: NotificationOpenProblem?
    @Published var notificationPlanVersion: Int?
    @Published var notificationMessageID: String?
    @Published var sharedPlanResult: CloudPlanningResult?
    var sharedPlanScope: CloudScope?
    var openingNotification = false
    var cloudRestoreFinished = false
    var hasImportedSessions = false
    private var externalRuns: [String: String] = [:]
    // Each live card's last successful status check: when it came, and the last
    // state it reported other than unknown.
    private var liveConfirmed: [String: (at: Date, state: String)] = [:]
    var clock: () -> Date = Date.init
    // How long a failed or slow status check keeps a card's last confirmed state.
    static let liveGrace: TimeInterval = 90
    private var backgroundPoll: Task<Void, Never>?
    @Published var shareSheet: CampSession?
    @Published var planPromotionSheet: CampSession?
    @Published var executionSheet: CampSession?
    @Published var contextInspection: ContextInspection?
    @Published var reviewingPlan: String?
    @Published var planNavigation: PlanNavigationRequest?
    @Published var selectedChildID: String?
    var selectedChild: ChildSession? { children.first { $0.id == selectedChildID } }
    var implementationTranscriptReader: ((CampSession, Int) async throws -> Transcript)?
    @Published var cloudSessions: [String: CloudSession] = [:] { didSet { filterRevision += 1 } }
    @Published var recentType = "All types"
    @Published var remoteHasMore = false
    private var cloudHistory: [String: [CloudMessage]] = [:]
    private var cloudHistoryBefore: [String: Int64] = [:]
    private var cloudHistoryRevision: [String: Int64] = [:]
    @Published var sessions: [CampSession] = [] { didSet { filterRevision += 1; sessionsRevision += 1 } }
    @Published var sources: [CampSource] = []
    @Published var stages: [String: Stage] = [:] { didSet { filterRevision += 1 } }
    @Published var selectedID: String? { didSet { if selectedID != oldValue { retryDeferredRemovals() } } }
    @Published var sourceFilter = "all"
    @Published var search = ""
    @Published var view = "Board"
    // The first snapshot, a manual refresh or the fallback scan is running.
    var importing: Bool { fallbackScanning || feedPhase == .starting || feedCatchUp == .refresh }
    @Published private(set) var feedPhase = SessionFeed.Phase.stopped
    @Published private(set) var feedCatchUp = SessionFeed.CatchUp.none
    @Published private var fallbackScanning = false
    @Published var loading = false
    @Published var messages: [Message] = []
    @Published var historyTotal = 0
    @Published var draft = ""
    @Published var preparingPrompts: Set<String> = []
    @Published var conversations: [String: LocalConversation] = [:] { didSet { filterRevision += 1; if conversations.count < oldValue.count { retryDeferredRemovals() } } }
    var liveText: String {
        if selected?.isCloud == true { return cloud.live.messages.last?.text ?? "" }
        return selected.flatMap { conversation($0)?.text } ?? ""
    }
    var runningID: String? { selected.flatMap { conversation($0) == nil ? nil : $0.id } }
    @Published var queuedPrompts: [QueuedPrompt] = []
    @Published var enabledQueues: Set<String> = []
    let autoContinue: AutoContinue
    // Sessions Camp is moving to another account; their cards stay in progress.
    @Published var movingSessions: Set<String> = [] { didSet { filterRevision += 1 } }
    // Copies a committed move left behind, and each chain's current session.
    var movedAway: Set<String> = []
    var moveTargets: Set<String> = []
    // Sessions whose continuation waits for its busy profile.
    var parkedQueues: Set<String> = []
    var accountResume: Task<Void, Never>?
    var movesRecovered = false
    var accountsChecked = false
    var sessionMover: ((SessionMoveRequest) async throws -> SessionMoveReceipt)?
    var queuePaused: Bool {
        get { selectedID.map { !enabledQueues.contains($0) } ?? true }
        set { guard let selectedID else { return }; pauseQueue(selectedID, newValue) }
    }
    func controlsCloudTurn(_ session: CampSession) -> Bool {
        guard let remote = cloudSessions[session.id], (remote.executionLocation == "cloud" || cloud.live.head?.localContinuation == true),
              remote.ownerUserId == cloud.credential?.actor.userId, cloud.live.sessionID == remote.id else { return false }
        return cloud.live.head?.running == true
    }
    func chatRunning(_ session: CampSession) -> Bool { conversation(session) != nil || controlsCloudTurn(session) }
    var readyToSteer: Bool {
        guard let selected else { return false }
        if controlsCloudTurn(selected), let head = cloud.live.head {
            return head.state == "started" && cloud.requests.first(where:{$0.id == head.id})?.isPlanning != true
        }
        return conversation(selected)?.ready ?? false
    }
    var steering: Bool {
        guard let selected else { return false }
        if controlsCloudTurn(selected), let head = cloud.live.head { return cloud.pendingControl(requestID:head.id,kind:"steer") }
        return conversation(selected)?.steering ?? false
    }
    // A new message is an error unless showBanner gives it another tone.
    @Published var banner = "" { didSet { if banner != oldValue { bannerTone = .error } } }
    @Published private(set) var bannerTone = CampBannerTone.error
    func showBanner(_ message: String, tone: CampBannerTone) { banner = message; bannerTone = tone }
    // Shown beside the banner while the banner still says this message.
    @Published var bannerAction: CampBannerAction?
    @Published var sourceSheet = false
    @Published var sourceTab = "Local"
    @Published var executionDefaultsMessage = ""
    @Published var creatingPlan = false
    @Published var sourceError = ""
    @Published var projectSheet = false
    @Published var permissionSheet: CampSession?
    // Settings the next Permissions sheet starts from, set by "Allow edits".
    var permissionPreset: PermissionSettings?
    @Published var newSessionSheet: NewSessionDraft?
    @Published var newSessionStarting: String?
    @Published var newSessionError = ""
    @Published var newSessionNeedsKey: ModelProviderKeyMissing?
    // A New session sheet waiting for its profile's key in Model providers.
    var pendingNewSession: NewSessionDraft?
    let sessionPermissions: LocalPermissions
    @Published var projectFilter = "all" { didSet { filterRevision += 1 } }
    let projects: LocalProjects
    private(set) var cloudProjectIndex: [String:CampProject] = [:]
    @Published var activity: [String: LiveState] = [:] { didSet { filterRevision += 1 } }
    @Published var modelCatalogs: [String: [ModelOption]] = [:]
    @Published var modelChoices: [String: String] = [:]
    @Published var modelTuning: [String: [String: ModelTuning]] = [:]
    @Published var activityError = ""
    @Published var importError = ""
    @Published var subagentsParent: CampSession?
    @Published var children: [ChildSession] = []
    @Published var childrenLoading = false
    // Subagents each session showed when its list last loaded, for the board's
    // Subagents control. Set alongside `children`, which already republishes.
    private(set) var subagentCounts: [String: Int] = [:]
    // Set by a card's Subagents control so the chat opens on the subagent list.
    @Published var revealSubagents = false
    // The card being dragged, so columns can say whether they take it before the drop.
    var draggedCard: CampSession?
    private var cardDragWatch: Task<Void, Never>?
    private var childrenRequestID = UUID()
    private var childrenTask:Task<Void,Never>?
    private var observing = false
    private let codexWatch = CodexActivityWatch()
    private var polledActivity = ActivityResult(activity: [], sessions: [], models: [:], errors: [:])
    private var codexActivity = CodexActivityUpdate(activity: [], sessions: [], errors: [:])
    private var scanning = false
    private var refreshPending = false
    let feed: SessionFeed
    // Diffs wait here for the next board update: new, removed and renamed
    // cards at most every 250 ms, cards whose time alone moved once a second.
    private var pendingFeed = SessionFeedBatch()
    private var feedApply: Task<Void, Never>?
    private var feedApplyDue: ContinuousClock.Instant?
    private var feedApplied: ContinuousClock.Instant?
    private var feedMerging = false
    private var feedEpoch = 0
    private var failedRoots: Set<String> = [] { didSet { if failedRoots != oldValue { retryDeferredRemovals() } } }
    // Cards the feed removed while they were kept (open, running, moving or
    // on a failed profile). The helper sends a removal once, so the store
    // applies it again when the card is no longer kept.
    private var deferredRemovals = Set<String>()
    private func retryDeferredRemovals() {
        let ids = deferredRemovals.subtracting(pendingFeed.upserts.keys)
        guard !ids.isEmpty else { return }
        pendingFeed.removed.formUnion(ids); pendingFeed.structural = true
        scheduleFeedApply()
    }
    private var sessionsRevision = 0
    private var sessionIndex: [String: Int] = [:]
    private var sessionIndexRevision = -1
    private var indexSave: Task<Void, Never>?
    private var indexSavedAt: Date?
    private var wakeObserver: NSObjectProtocol?
    private var activityRepoll = false
    private var historyRequestID: String?
    private let transcriptWatch = TranscriptWatch()
    private var historyDirty = false
    private var historyLimit = 120
    private var readGeneration = UUID()
    var drafts: [String: String] = [:]
    var filterRevision = 0
    private var cachedFilterRevision = -1
    private var cachedFilterSearch = ""
    private var cachedFilterSource = ""
    private var cachedFiltered: [CampSession] = []
    private var cachedVisibleRevision = -1
    private var cachedVisible: [CampSession] = []
    private var cachedCountRevision = -1
    private var cachedCounts: [String: Int] = [:]
    private var sharingSelection: Set<String> = []
    private var activeRequestSessions: Set<String> = []
    private var cachedBoardRevision = -1
    private var cachedBoardSearch = ""
    private var cachedBoardSource = ""
    private var cachedBoard: [Stage: [CampSession]] = [:]
    private var cachedRecentRevision = -1
    private var cachedRecentType = ""
    private var cachedRecent: [CampSession] = []
    private let stateDirectory: URL
    let conversationProcess: () throws -> Process
    private let decoder = JSONDecoder()
    var executionContextReader: ((CampSession) async throws -> ExecutionContext)?
    var permissionCatalogReader: ((CampSession) async throws -> PermissionCatalog)?
    var cloudChildReader: ((CloudSession) async throws -> CloudChildHistoryList)?
    var selected: CampSession? { sessions.first { $0.id == selectedID } }
    private var continuationMirrors: [String: String] = [:]
    private var continuationSources: [String: CampSession] = [:]
    func applyContinuationBindings(_ bindings: [LocalContinuationBinding]) {
        var mirrors: [String: String] = [:]
        var sources: [String: CampSession] = [:]
        for binding in bindings {
            guard let current = cloudSessions["camp:" + binding.session.id], binding.matches(current) else { continue }
            sources["camp:" + current.id] = binding.nativeSession
            guard let id = binding.providerSessionID else { continue }
            mirrors[binding.target.provider + "\0" + binding.target.root + "\0" + id] = "camp:" + current.id
        }
        if mirrors != continuationMirrors || sources != continuationSources {
            continuationMirrors = mirrors; continuationSources = sources; filterRevision += 1; objectWillChange.send()
        }
        if let current = selected, !current.isCloud,
           let destination = mirrors[current.provider + "\0" + current.root + "\0" + current.sessionID],
           let ticket = sessions.first(where: { $0.id == destination }) { open(ticket) }
    }
    private func matchesLocalShare(_ share: LocalShare, _ remote: CloudSession) -> Bool {
        remote.provider == share.local.provider && remote.localSessionId == share.local.sessionID &&
        remote.profileId == (share.profile?.id ?? share.remote?.profileId)
    }
    var visibleSessions: [CampSession] {
        if cachedVisibleRevision == filterRevision { return cachedVisible }
        let locals = Set(sharing.shares.filter { share in
            guard let remote = cloudSessions["camp:" + share.id] else { return false }
            return share.shared || share.syncToCloud == true &&
                (remote.executionLocation == "cloud" || !matchesLocalShare(share, remote))
        }.map { $0.local.id })
        // Only private shares need the set of every local id.
        let privateShares = sharing.shares.filter { !$0.shared }
        let localIDs = privateShares.isEmpty ? [] : Set(sessions.filter { !$0.isCloud }.map(\.id))
        let privateMirrors = Set(privateShares.filter { share in
            localIDs.contains(share.local.id) && cloudSessions["camp:" + share.id].map { $0.executionLocation != "cloud" && matchesLocalShare(share, $0) } == true
        }.map { "camp:" + $0.id })
        let implementations = Set(planning.tickets.compactMap(\.implementation).filter(\.providerSessionCreated).map { $0.executor.session.provider + "\0" + $0.context.profile + "\0" + $0.providerSessionID })
        // Read once, outside the per-card loop; the key is built only when a
        // card can match it.
        let moved = movedAway, mirrors = continuationMirrors, keyed = !implementations.isEmpty || !mirrors.isEmpty
        cachedVisible = sessions.filter { s in
            guard !locals.contains(s.id), !privateMirrors.contains(s.id), !moved.contains(s.id) else { return false }
            guard keyed else { return true }
            let key = s.provider + "\0" + s.root + "\0" + s.sessionID
            return (s.isPlan || !implementations.contains(key)) && (s.isCloud || mirrors[key] == nil)
        }
        cachedVisibleRevision = filterRevision; return cachedVisible
    }
    func sessionCount(_ kind: String) -> Int {
        if cachedCountRevision != filterRevision {
            let state = stateSnapshot(), visible = visibleSessions
            var counts = ["all": visible.count, "active": 0, "Codex": 0, "Claude": 0]
            for session in visible {
                counts[session.provider, default: 0] += 1
                if state.busy(session) { counts["active", default: 0] += 1 }
            }
            cachedCounts = counts; cachedCountRevision = filterRevision
        }
        return cachedCounts[kind, default: 0]
    }
    var filtered: [CampSession] {
        if cachedFilterRevision == filterRevision && cachedFilterSearch == search && cachedFilterSource == sourceFilter { return cachedFiltered }
        // @Published reads cost about 1 µs each; read them once, not per card.
        let state = stateSnapshot(), source = sourceFilter, project = projectFilter, query = search
        cachedFiltered = visibleSessions.filter { s in
            (source == "all" || (source == "active" && state.busy(s)) || s.sourceID == source || s.provider == source) &&
            (project == "all" || projectMatches(s)) && (query.isEmpty || (s.title + " " + s.cwd + " " + s.sourceLabel + " " + projectLabel(s)).localizedCaseInsensitiveContains(query))
        }
        cachedFilterRevision = filterRevision; cachedFilterSearch = search; cachedFilterSource = sourceFilter
        return cachedFiltered
    }
    private func stateSnapshot() -> SessionStateSnapshot {
        var running = Set(conversations.keys)
        var waiting = Set(conversations.filter { !$0.value.approvals.isEmpty }.keys)
        running.formUnion(planning.tickets.filter { $0.stage == .progress }.map(\.id))
        running.formUnion(movingSessions)
        running.formUnion(sharedPlanning.tickets.filter { $0.stage == .progress }.map { "camp-plan:" + $0.id })
        var observed = activity
        for plan in planning.tickets { if let state = activityFor(plan.session) { observed[plan.id] = state } }
        for share in sharing.shares where running.contains(share.local.id) { running.insert("camp:" + share.id) }
        for share in sharing.shares where waiting.contains(share.local.id) { waiting.insert("camp:" + share.id) }
        return SessionStateSnapshot(running: running, waiting: waiting, activity: observed, remote: cloudSessions,
            requests: Set(cloud.requests.filter { !$0.isIsolatedWork && ["claimed", "started", "cancel_requested"].contains($0.state) }.map(\.sessionId)), stages: stages)
    }
    func boardSessions(_ stage: Stage) -> [CampSession] {
        if cachedBoardRevision != filterRevision || cachedBoardSearch != search || cachedBoardSource != sourceFilter {
            let state = stateSnapshot()
            var grouped: [Stage: [CampSession]] = [:]
            for session in filtered { grouped[state.stage(session), default: []].append(session) }
            cachedBoard = grouped; cachedBoardRevision = filterRevision; cachedBoardSearch = search; cachedBoardSource = sourceFilter
        }
        return cachedBoard[stage] ?? []
    }
    init(stateDirectory: URL = Bridge.support, conversationProcess: @escaping () throws -> Process = { try Bridge.process("conversation") }, feed: SessionFeed? = nil) {
        Task.detached(priority: .utility) { AttachmentTemporaryFiles.removeAbandoned() }
        self.feed = feed ?? SessionFeed()
        onboarding = CampOnboarding(directory: stateDirectory)
        executionDefaults = ExecutionDefaults(directory: stateDirectory)
        self.stateDirectory = stateDirectory
        self.mentions = SessionMentions(directory: stateDirectory)
        self.planning = LocalPlanning(directory: stateDirectory, makeProcess: conversationProcess)
        self.notifications = CampNotifications(directory: stateDirectory)
        self.sessionPermissions = LocalPermissions(directory: stateDirectory)
        self.autoContinue = AutoContinue(directory: stateDirectory)
        self.modelProviders = ModelProviders(keys: ModelProviderKeys.store)
        self.conversationProcess = conversationProcess
        #if CAMP_DEVELOPMENT
        cloud = CampConnection(directory: stateDirectory.appendingPathComponent("cloud"), vault: ProcessInfo.processInfo.environment["CAMP_DEV_EPHEMERAL_CREDENTIALS"] == "1" ? MemoryCampCredentials() : CampKeychain(), allowLoopback: true)
        #elseif CAMP_TESTING
        cloud = CampConnection(directory: stateDirectory.appendingPathComponent("cloud"), vault: MemoryCampCredentials(), allowLoopback: true)
        #else
        cloud = CampConnection(directory: stateDirectory.appendingPathComponent("cloud"))
        #endif
        projects = LocalProjects(cache: cloud.cache)
        sharing = CampSharing(cache: cloud.cache)
        sharedPlanning = CampPlanning(cache: cloud.cache)
        planPromotion = CampPlanPromotion(cache: cloud.cache, sharing: sharing)
        planPromotion.upload.installed = { [weak sharedPlanning] result in try await sharedPlanning?.install(result) }
        planPromotion.changed = { [weak self] in self?.syncPlans() }
        planPromotion.completed = { [weak self] localID, remoteID in
            guard let self else { return }
            if self.selectedID == localID, let local = self.planning.ticket(localID), !self.isBusy(local.session) { self.openSharedPlan(remoteID) }
            self.showBanner("Saved to Camp", tone: .success)
        }
        sharing.localChildren = { [weak self] session in self?.activityFor(session)?.children ?? [] }
        projects.changed = { [weak self] in self?.projectsChanged() }
        sharedPlanning.changed = { [weak self] in self?.syncSharedPlans() }
        sharedPlanning.created = { [weak self] draft, id in
            guard let self, self.selectedID == "camp-plan-draft:" + draft else { return }
            self.openSharedPlan(id)
        }
        modelProviders.changed = { [weak self] in self?.refresh() }
        modelProviders.keySaved = { [weak self] profile in self?.resumeNewSession(after: profile) }
        notifications.seedPlans(planning.tickets)
        notifications.openRequested = { [weak self] in Task { await self?.openPendingNotification() } }
        try? FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let index = LocalSessionIndex.read(directory: stateDirectory) {
            sessions = index.sessions; sources = index.sources; selectedID = sessions.first?.id
        }
        if let data = try? Data(contentsOf: stateDirectory.appendingPathComponent("model-tuning.json")), let saved = SavedModelTuning.decode(data) { modelTuning = saved }
        if let data = try? Data(contentsOf: stateDirectory.appendingPathComponent("models.json")), let saved = try? decoder.decode([String: String].self, from: data) { modelChoices = saved }
        if let data = try? Data(contentsOf: stateDirectory.appendingPathComponent("board.json")), let saved = try? decoder.decode([String: Stage].self, from: data) { stages = saved }
        if let data = try? Data(contentsOf: stateDirectory.appendingPathComponent("recent-filter.json")), let saved = try? decoder.decode(String.self, from: data), ["All types", "Planning", "Codex", "Claude"].contains(saved) { recentType = saved }
        if let data = try? Data(contentsOf: stateDirectory.appendingPathComponent("queued-prompts.json")), let saved = try? decoder.decode([QueuedPrompt].self, from: data) {
            queuedPrompts = saved.map { item in var item = item; if ["sending", "running", "moving"].contains(item.state) { item.state = "needsReview" }; return item }
            saveQueue()
        }
        refreshMoveIndex()
        sharing.localSession = { [weak self] id in self?.sessions.first { $0.id == id && !$0.isCloud } }
        sharing.localStatus = { [weak self] local in
            guard let self else { return LocalShareStatus(model: local.model, state: "unknown", stage: "Ready", externalOwner: false) }
            let live = self.activity[local.id]
            let run = self.conversations[local.id]
            return LocalShareStatus(model: self.effectiveModel(local), state: run != nil ? (run!.approvals.isEmpty ? "running" : "waiting") : live?.state ?? "idle", stage: self.stage(local).rawValue, externalOwner: live != nil)
        }
        sharing.changed = { [weak self] in
            guard let self else { return }
            let selection = Set(self.sharing.shares.map {
                [$0.id, $0.local.id, String($0.shared), String($0.syncToCloud == true),
                 $0.profile?.id ?? "", $0.remote?.profileId ?? "", $0.remote?.localSessionId ?? ""].joined(separator: ":")
            })
            if self.sharingSelection != selection {
                self.sharingSelection = selection; self.filterRevision += 1; self.objectWillChange.send()
                self.cloud.worker.scan()
            }
        }
        sharing.published = { [weak cloud] value, scope, epoch in await cloud?.acceptPublishedSession(value, scope: scope, epoch: epoch) }
        cloud.worker.nativeSession = { [weak sharing] remote in sharing?.native(for: "camp:" + remote.id) }
        cloud.worker.makeContinuationProcess = conversationProcess
        cloud.worker.available = { [weak self] local in
            guard let self else { return false }
            return self.activity[local.id] == nil && self.conversations.count + self.planning.activeCount + self.cloud.worker.activePlanningCount < 4 && !self.planning.uses(local.provider) && !self.conversations.values.contains { $0.session.provider == local.provider && $0.session.root == local.root }
        }
        cloud.worker.execute = { [weak self] local, request, prompt, history, contexts, completed in
            guard let self else { return nil }
            if request.isImplementation {
                let run = LocalConversation(session: local, history: [], prompt: prompt, promptID: request.id)
                run.completed = completed
                do {
                    try run.start(prompt: prompt, model: request.model, tuning: ModelTuning(effort: request.effort, speed: request.speed), contexts: contexts, mode: .implementation, executionApproved: true, newSession: (request.providerSessionId ?? "").isEmpty, executionContext: request.executionContext ?? "", permissions: request.permissionSettings, teammateRequest: request.requesterUserId != request.ownerUserId, makeProcess: self.conversationProcess)
                    return run
                } catch { return nil }
            }
            if request.isPlanning {
                let run = LocalConversation(session: local, history: [], prompt: prompt)
                run.completed = completed
                do {
                    try run.start(prompt: prompt, model: request.model, tuning: ModelTuning(effort: request.effort, speed: request.speed), contexts: contexts, mode: .planning, teammateRequest: request.requesterUserId != request.ownerUserId, makeProcess: self.conversationProcess)
                    return run
                } catch { return nil }
            }
            let references = request.sources.map { SessionReference(id: "camp:" + $0.sessionId, scope: self.cloud.scope?.key, cloud: $0) }
            guard self.start(local, prompt: prompt, model: request.model, tuning: ModelTuning(effort: request.effort, speed: request.speed), history: history, contexts: contexts, references: references, notifyCompletion: false, localTools: request.requesterUserId == request.ownerUserId, completion: completed) else { return nil }
            return self.conversations[local.id]
        }
        cloud.worker.requestUpdated = { [weak cloud] value in Task { await cloud?.acceptWorkerRequest(value) } }
        sharedPlanning.implementationDispatched = { [weak cloud] value in
            Task { await cloud?.acceptWorkerRequest(value); cloud?.worker.scan() }
        }
        codexWatch.changed = { [weak self] value in
            self?.applyCodexActivity(value)
        }
        self.feed.snapshot = { [weak self] result in
            guard let self else { return }
            // A snapshot replaces every earlier diff, including one being merged.
            self.feedEpoch += 1; self.pendingFeed = SessionFeedBatch()
            self.feedApply?.cancel(); self.feedApply = nil; self.feedApplyDue = nil
            self.applyImport(result)
            self.pollActivity()
            // A restarted feed may have missed turns in the open chat.
            if self.view == "Chat" { self.historyChanged() }
        }
        self.feed.changed = { [weak self] diff in self?.applyFeed(diff) }
        self.feed.activityDirty = { [weak self] _ in self?.activityChanged() }
        self.feed.childrenDirty = { [weak self] ids in
            // Running parents already get their subagents from live activity.
            guard let self, let parent = self.subagentsParent, ids.contains(parent.id), self.selectedID == parent.id,
                  self.activity[parent.id]?.state != "running" else { return }
            self.loadChildren(parent)
        }
        self.feed.stateChanged = { [weak self] in
            guard let self else { return }
            if self.feedPhase != self.feed.phase { self.feedPhase = self.feed.phase }
            if self.feedCatchUp != self.feed.catchUp { self.feedCatchUp = self.feed.catchUp }
        }
        self.feed.unavailable = { [weak self] _ in self?.scanOnce() }
        cloud.requestChanged = { [weak self] value in
            self?.cloud.worker.changed(value)
            if value.isIsolatedWork { self?.sharedPlanning.refresh() }
        }
        cloud.notificationsChanged = { [weak self] values, scope, live in self?.notifications.applyCloud(values, scope: scope, live: live) }
        cloud.planningChanged = { [weak self] id in
            self?.cloud.worker.scan()
            self?.sharedPlanning.refresh()
        }
        notifications.cloudAction = { [weak cloud] scope, ids, action in
            guard let cloud else { throw CampCloudError.cacheUnavailable }
            try await cloud.queueNotificationAction(scope: scope, ids: ids, action: action)
        }
        cloud.sessionsChanged = { [weak self] sessions, projects, scope in
            guard let self else { return }
            if scope == nil, let previous = self.notifications.scope { self.notifications.prune(scope: previous, allowed: []) }
            self.notifications.setScope(scope)
            self.applyCloud(sessions, projects: projects)
            self.applyContinuationBindings(Array(self.cloud.localContinuations.values))
            if let result = self.sharedPlanResult,
               self.sharedPlanScope != scope || !result.referencedSessions.isSubset(of: Set(sessions.map(\.id))) {
                self.sharedPlanResult = nil; self.view = "Board"
            }
            if let scope {
                let plans = self.notifications.entries.filter { $0.scope == scope && $0.cloudPlanID != nil }.map(\.sessionID)
                self.notifications.prune(scope: scope, allowed: Set(sessions.map { "camp:" + $0.id } + plans))
            }
            if let scope, let actor = self.cloud.credential?.actor, let client = self.cloud.client, let token = self.cloud.credential?.token {
                let transport = AuthenticatedCampPublisher(client: client, token: token)
                self.sharing.attach(scope: scope, actor: actor, transport: transport)
                self.cloud.worker.attach(scope: scope, actor: actor, transport: transport, sessions: sessions)
                self.sharedPlanning.attach(scope: scope, actor: actor, transport: transport, sessions: sessions)
                self.planPromotion.attach(scope: scope, actor: actor, transport: transport, sessions: sessions)
            } else {
                self.sharing.attach(scope: nil, actor: nil, transport: nil)
                self.cloud.worker.attach(scope: nil, actor: nil, transport: nil, sessions: [])
                self.sharedPlanning.attach(scope: nil, actor: nil, transport: nil, sessions: [])
                self.planPromotion.attach(scope: nil, actor: nil, transport: nil, sessions: [])
            }
        }
        cloud.transcriptChanged = { [weak self] id in
            guard let self, self.selectedID == "camp:" + id else { return }
            self.loadHistory(silent: true)
        }
        cloud.childrenChanged = { [weak self] id in
            if self?.contextInspection?.sourceID=="camp:"+id,self?.contextInspection?.childID != nil {self?.contextInspection=nil}
            guard let self,let session=self.selected,session.id=="camp:"+id else{return}
            self.loadChildren(session)
        }
        cloud.execution.changed = { [weak self] id in Task {
            guard let self else{return}
            await self.cloud.refreshSession(id)
            guard self.view == "Chat",let local=self.sharing.shares.first(where:{$0.id==id})?.local,
                  self.selectedID==local.id || self.selectedID=="camp:"+id else{return}
            if let remote=self.sessions.first(where:{$0.id=="camp:"+id}),self.cloudSessions[remote.id]?.executionLocation=="cloud" {self.open(remote)}
        } }
        cloud.transfers.changed = cloud.execution.changed
        cloud.live.changed = { [weak self] in
            guard let self, self.selectedID == self.cloud.live.sessionID.map({ "camp:" + $0 }) else { return }
            self.objectWillChange.send()
        }
        cloud.controlsChanged = { [weak self] in self?.objectWillChange.send() }
        planning.available = { [weak self] planner in
            guard let self else { return false }
            return !self.cloud.worker.usesPlanningProvider(planner.session.provider) && self.conversations.count + self.planning.activeCount + self.cloud.worker.activePlanningCount < 4 &&
                !self.conversations.values.contains { $0.session.provider == planner.session.provider && $0.session.root == planner.session.root }
        }
        planning.prepare = { [weak self] planner, references in
            guard let self, let current = self.sessions.first(where: { $0.id == planner.session.id }),
                  current.root == planner.session.root, current.sourceID == planner.session.sourceID else {
                throw CampError.message("This planner profile is no longer imported")
            }
            if let backend = current.backend, backend.keyRequired, !ModelProviderKeys.store.contains(account: backend.keyAccount) {
                let missing = ModelProviderKeyMissing(profile: current.root, provider: backend.providerName)
                self.showMissingKey(missing); throw missing
            }
            if current.backend != nil && !references.isEmpty { throw CampError.message(ModelProviders.attachedSessionsRefusal) }
            let caps = self.availableModels(current).first { $0.id == planner.model }
            if let caps {
                guard (planner.tuning.effort.isEmpty || caps.efforts.contains(planner.tuning.effort)), planner.tuning.speed.isEmpty || caps.speeds.contains(planner.tuning.speed) else {
                    throw CampError.message("The selected planner settings are no longer supported")
                }
            } else if !planner.tuning.effort.isEmpty || !planner.tuning.speed.isEmpty {
                throw CampError.message("Refresh the planner model's available settings before starting")
            }
            try self.mentions.record(references)
            return try await self.resolveContexts(references, destination: current)
        }
        planning.changed = { [weak self] structural in
            guard let self else { return }
            if structural { self.syncPlans(); self.resumeParkedQueues() }
            if structural { self.notifications.observePlans(self.planning.tickets) }
        }
        syncPlans()
    }
    private func syncPlans() {
        guard !planning.tickets.isEmpty else { return }
        let current = stateSnapshot()
        let plans = planning.tickets.filter { !planPromotion.replaces($0) || current.busy($0.session) }.map(\.session)
        sessions = (plans + sessions.filter { !$0.isPlan || $0.isSharedPlan }).sorted { $0.updated > $1.updated }
        for plan in planning.tickets { stages[plan.id] = plan.stage }
    }
    func projectsChanged() { filterRevision += 1; objectWillChange.send() }
    var localHealth: LocalSyncHealth {
        let problems = [importError, activityError].filter { !$0.isEmpty }.joined(separator: " · ")
        if !problems.isEmpty { return LocalSyncHealth(state: .problem, title: "Local sync needs attention", detail: problems) }
        if feedPhase == .reconnecting && !fallbackScanning { return LocalSyncHealth(state: .paused, title: "Live updates paused", detail: "Reconnecting to your session folders") }
        // Name only the providers this Mac has profiles for.
        let providers = ["Codex", "Claude"].filter { provider in sources.contains { $0.provider == provider } }.joined(separator: " and ")
        if importing { return LocalSyncHealth(state: .syncing, title: "Syncing local sessions", detail: providers.isEmpty ? "Reading your session folders" : "Reading your \(providers) folders") }
        if feedCatchUp == .wake { return LocalSyncHealth(state: .syncing, title: "Syncing local sessions", detail: "Catching up after sleep") }
        return LocalSyncHealth(state: .ok, title: "Local on this Mac", detail: providers.isEmpty ? "Live updates from your session folders" : "Live updates from \(providers)")
    }
    // Sidebar filters and search narrow the board, so choosing one shows it.
    func showBoard(source: String? = nil, project: String? = nil) {
        if let source { sourceFilter = source }
        if let project { projectFilter = project }
        view = "Board"
    }
    var filtersActive: Bool { !search.isEmpty || sourceFilter != "all" || projectFilter != "all" }
    func clearFilters() { search = ""; sourceFilter = "all"; projectFilter = "all" }
    var recentSessions: [CampSession] {
        if cachedRecentRevision == filterRevision && cachedRecentType == recentType { return cachedRecent }
        let type = recentType
        cachedRecent = Array(visibleSessions.lazy.filter { type == "All types" || $0.provider == type }.sorted { $0.updated > $1.updated }.prefix(10))
        cachedRecentRevision = filterRevision; cachedRecentType = recentType
        return cachedRecent
    }
    func setRecentType(_ value: String) {
        guard ["All types", "Planning", "Codex", "Claude"].contains(value) else { return }
        recentType = value
        if let data = try? JSONEncoder().encode(value) { try? data.write(to: stateDirectory.appendingPathComponent("recent-filter.json"), options: .atomic) }
    }
    func applyCloud(_ values: [CloudSession], projects: [CloudProject]) {
        let newProjects=Dictionary(uniqueKeysWithValues:projects.map { ($0.id,$0) })
        if cloudProjectIndex != newProjects { cloudProjectIndex=newProjects; projectsChanged() }
        let previous = cloudSessions
        let next = Dictionary(uniqueKeysWithValues: values.map { ("camp:" + $0.id, $0) })
        if let inspection=contextInspection, !inspection.remainsVisible(scope:cloud.scope?.key,permissionRevision:next[inspection.sourceID]?.permissionRevision, availablePermissions:next.mapValues(\.permissionRevision)) { contextInspection=nil }
        if cloudSessions != next { cloudSessions = next }
        let active = Set(cloud.requests.filter { !$0.isIsolatedWork && ["claimed", "started", "cancel_requested"].contains($0.state) }.map(\.sessionId))
        if activeRequestSessions != active { activeRequestSessions = active; filterRevision += 1; objectWillChange.send() }
        let names = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0.name) })
        let imported = values.filter { !$0.isHistoryOnly }.map { value in
            CampSession(id: "camp:" + value.id, sessionID: value.localSessionId, provider: value.provider, sourceID: "camp-profile:" + value.profileId, sourceLabel: value.profileLabel, root: "", title: value.title, cwd: names[value.projectId] ?? "Shared project", updated: value.updatedAt.timeIntervalSince1970, path: "", accountID: value.ownerUserId, archived: value.stage == "Done", model: value.model)
        }
        for (id, value) in cloudSessions where previous[id]?.stage != value.stage || value.revision > (previous[id]?.revision ?? 0) { stages[id] = Stage(rawValue: value.stage) ?? .ready }
        let updatedSessions = (sessions.filter { !$0.isCloud || $0.isSharedPlan } + imported).sorted { $0.updated > $1.updated }
        if sessions != updatedSessions { sessions = updatedSessions }
        for run in conversations.values where run.references.contains(where: { reference in
            guard let source = reference.cloud else { return false }
            return reference.scope != cloud.scope?.key || next[reference.id]?.permissionRevision != source.permissionRevision
        }) { run.stop() }
        checkPlanningSources()
        if let selectedID, let binding = sharing.shares.first(where: { "camp:" + $0.id == selectedID && !$0.shared }),
           let remote = cloudSessions[selectedID], !remote.shared, remote.executionLocation != "cloud", matchesLocalShare(binding, remote), sessions.contains(where: { $0.id == binding.local.id }) {
            self.selectedID = binding.local.id; readGeneration = UUID()
            if let run = conversations[binding.local.id] { messages = run.messages; banner = run.notice }
            else { messages = []; loadHistory() }
        }
        if let selectedID, selectedID.hasPrefix("camp:"), cloudSessions[selectedID] == nil {
            self.selectedID = nil; messages = []; cloudHistory = [:]; readGeneration = UUID()
            childrenTask?.cancel();childrenTask=nil
            children=[];selectedChildID=nil;subagentsParent=nil;childrenRequestID=UUID();childrenLoading=false
        }
    }
    func isBusy(_ s: CampSession) -> Bool {
        stateSnapshot().busy(s)
    }
    func activityFor(_ s: CampSession) -> LiveState? {
        if let direct = activity[s.id] { return direct }
        guard s.isPlan, let execution = planning.ticket(s.id)?.implementation, execution.providerSessionCreated else { return nil }
        return activity[execution.executor.session.sourceID + ":" + execution.providerSessionID]
    }
    func stage(_ session: CampSession) -> Stage {
        if stateSnapshot().waiting.contains(session.id) || cloudSessions[session.id]?.state == "waiting" { return .attention }
        if stateSnapshot().busy(session) { return .progress }
        if let plan = planning.ticket(session.id) { return plan.stage }
        return stateSnapshot().stage(session)
    }
    func modelLabel(_ s: CampSession) -> String { modelChoices[s.id] ?? (s.model.isEmpty ? "Session default" : s.model) }
    func reportedSettings(_ s: CampSession) -> ReportedModelSettings? {
        if let run = conversation(s) { return run.reportedSettings }
        if let remote = cloudSessions[s.id], cloud.live.sessionID == remote.id, let head = cloud.live.head, head.running {
            return ReportedModelSettings(model:head.model.isEmpty ? nil : head.model,effort:head.effort.isEmpty ? nil : head.effort,speed:head.speed.isEmpty ? nil : head.speed)
        }
        let native = localSource(for: s.id) ?? s
        guard let live = activityFor(native), ["running", "waiting"].contains(live.state) else { return nil }
        return ReportedModelSettings(model: live.model.isEmpty ? nil : live.model, effort: live.effort, speed: live.speed, ultracode: live.ultracode)
    }
    // What the session itself runs with: a running turn's reported values, else
    // the last ones the helper read. Camp's next-reply choice never counts, and
    // an unknown value stays nil.
    func sessionSettings(_ s: CampSession) -> ReportedModelSettings? {
        let native = localSource(for: s.id) ?? s
        let nonEmpty = { (value: String?) in value.flatMap { $0.isEmpty ? nil : $0 } }
        var result = ReportedModelSettings(model: nonEmpty(native.model), effort: nonEmpty(native.effort), speed: nonEmpty(native.speed), ultracode: native.ultracode == true ? true : nil)
        if let reported = reportedSettings(s) {
            result.model = nonEmpty(reported.model) ?? result.model
            result.speed = nonEmpty(reported.speed) ?? result.speed
            if let effort = nonEmpty(reported.effort) { result.effort = effort; result.ultracode = reported.ultracode == true ? true : nil }
            // Camp's own replies run without Ultracode.
            if conversation(s) != nil { result.ultracode = nil }
        }
        return result == ReportedModelSettings() ? nil : result
    }
    func selectModel(_ s: CampSession, _ model: String) {
        guard conversation(s) == nil else { return }
        rememberModel(model, for: s.id)
    }
    func rememberModel(_ model: String, for id: String) {
        modelChoices[id] = model.isEmpty ? nil : model
        saveModelChoices()
    }
    func saveModelChoices() {
        do {
            let url = stateDirectory.appendingPathComponent("models.json")
            try JSONEncoder().encode(modelChoices).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { banner = "Could not save the model choice: " + error.localizedDescription }
    }
    func effectiveModel(_ s: CampSession) -> String { modelChoices[s.id] ?? s.model }
    func capabilities(_ s: CampSession) -> ModelOption {
        let model = effectiveModel(s)
        return availableModels(s).first { $0.id == model } ?? ModelOption(id: model, label: model)
    }
    func availableModels(_ s: CampSession) -> [ModelOption] {
        let source = localSource(for: s.id)?.sourceID ?? s.sourceID
        return modelCatalogs[source] ?? []
    }
    func shareSource(_ s: CampSession) -> CampSession? {
        guard !s.isPlan else { return nil }
        guard s.isCloud else { return s }
        return publishedLocalSource(for: s.id)
    }
    func localSource(for id: String) -> CampSession? {
        continuationSources[id] ?? publishedLocalSource(for: id)
    }
    private func publishedLocalSource(for id: String) -> CampSession? {
        guard let share = sharing.shares.first(where: { "camp:" + $0.id == id }), let remote = cloudSessions[id],
              matchesLocalShare(share, remote) else { return nil }
        return sharing.native(for: id)
    }
    private func checkPlanningSources() {
        planning.sourcesChanged { references in
            references.allSatisfy { ref in
                if let source = ref.cloud { return ref.scope == self.cloud.scope?.key && self.cloudSessions[ref.id]?.permissionRevision == source.permissionRevision }
                return self.sessions.contains { $0.id == ref.id && !$0.isCloud }
            }
        }
        for run in conversations.values where !run.references.allSatisfy({ reference in
            if let source = reference.cloud { return reference.scope == cloud.scope?.key && cloudSessions[reference.id]?.permissionRevision == source.permissionRevision }
            return sessions.contains { $0.id == reference.id && !$0.isCloud }
        }) { run.stop() }
    }
    func tuning(_ s: CampSession) -> ModelTuning { modelTuning[s.id]?[effectiveModel(s)] ?? ModelTuning() }
    func tune(_ s: CampSession, effort: String? = nil, speed: String? = nil) {
        guard conversation(s) == nil else { return }
        let caps = capabilities(s)
        if let effort, !effort.isEmpty, !caps.efforts.contains(effort) { return }
        if let speed, !speed.isEmpty, !caps.speeds.contains(speed) { return }
        var choice = tuning(s)
        if let effort { choice.effort = effort }
        if let speed { choice.speed = speed }
        modelTuning[s.id, default: [:]][effectiveModel(s)] = choice
        saveModelTuning()
    }
    func saveModelTuning() {
        do {
            let url = stateDirectory.appendingPathComponent("model-tuning.json")
            try JSONEncoder().encode(SavedModelTuning(choices: modelTuning)).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { banner = "Could not save model settings: " + error.localizedDescription }
    }
    // Sessions arrive through the feed. Claude's live status still comes from
    // its CLI, so that one call stays on a 5 s loop until it has an event.
    func pollUpdates() {
        codexWatch.observe(sources)
        pollActivity()
        observeHistory()
    }
    func stopRuntimeObservation() {
        backgroundPoll?.cancel(); backgroundPoll = nil; codexWatch.stop(); feed.stop()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver); self.wakeObserver = nil }
    }
    func startBackgroundObservation() {
        guard backgroundPoll == nil else { return }
        Task { [weak self] in await self?.restoreCloudAndNotification() }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.feed.wake() }
        }
        backgroundPoll = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard let self else { return }; self.pollUpdates()
            }
        }
    }
    deinit { backgroundPoll?.cancel();childrenTask?.cancel();feedApply?.cancel();indexSave?.cancel() }
    func observeHistory() {
        guard view == "Chat", let s = selected else { transcriptWatch.stop(); return }
        guard !s.isCloud, !s.isSharedPlan, s.provider != "Planning" else { transcriptWatch.stop(); return }
        let source = executionSource(s) ?? s
        var paths = Set<String>()
        if !source.path.isEmpty {
            paths.insert(source.path)
            paths.insert(URL(fileURLWithPath: source.path).deletingLastPathComponent().path)
        }
        if source.provider == "Codex" {
            paths.insert(source.root)
            for name in ["thread_history_1.sqlite", "state_5.sqlite"] {
                paths.insert(source.root + "/" + name)
                paths.insert(source.root + "/" + name + "-wal")
            }
        }
        transcriptWatch.observe(paths.sorted()) { [weak self] in
            Task { @MainActor in self?.historyChanged() }
        }
    }
    private func historyChanged() {
        guard view == "Chat", runningID == nil else { return }
        if historyRequestID != nil { historyDirty = true }
        else { loadHistory(silent: true) }
    }
    // A Claude live registry changed; read status now, or again after the
    // call in flight.
    private func activityChanged() {
        if observing { activityRepoll = true } else { pollActivity() }
    }
    func pollActivity() {
        guard !observing, !sources.isEmpty else { return }
        observing = true
        let homes = sources
        Task {
            defer {
                observing = false
                if activityRepoll { activityRepoll = false; pollActivity() }
            }
            do {
                let values = try JSONSerialization.jsonObject(with: JSONEncoder().encode(homes))
                let selectedExecution = selected.flatMap { planning.ticket($0.id)?.implementation }
                let focus = selectedExecution.map { $0.executor.session.sourceID + ":" + $0.providerSessionID } ?? selectedID.flatMap { localSource(for: $0)?.id } ?? selectedID ?? ""
                let input = try JSONSerialization.data(withJSONObject: ["sources": values, "selectedID": focus])
                let result = try decoder.decode(ActivityResult.self, from: await Bridge.call("activity", input: input))
                applyActivity(result)
            } catch {
                applyActivity(ActivityResult(activity: [], sessions: [], models: modelCatalogs,
                    errors: Dictionary(uniqueKeysWithValues: sources.filter { $0.provider == "Claude" }.map { ($0.id, "Live status unavailable: " + error.localizedDescription) })))
            }
        }
    }
    func applyActivity(_ result: ActivityResult) {
        polledActivity = result
        applyCombinedActivity()
    }
    func applyCodexActivity(_ result: CodexActivityUpdate) {
        codexActivity = result
        applyCombinedActivity()
    }
    private func applyCombinedActivity() {
        let allowed = Set(sources.map(\.id))
        let result = ActivityResult(
            activity: polledActivity.activity + codexActivity.activity.filter { allowed.contains($0.sourceID) },
            sessions: polledActivity.sessions + codexActivity.sessions.filter { allowed.contains($0.sourceID) },
            models: polledActivity.models,
            errors: polledActivity.errors.merging(codexActivity.errors.filter { allowed.contains($0.key) }) { _, new in new })
        var next = Dictionary(result.activity.map { ($0.id, $0) }, uniquingKeysWith: { first, second in second.state == "running" ? second : first })
        let now = clock(), confirmed = liveConfirmed
        for (id, live) in next { liveConfirmed[id] = (now, live.state == "unknown" ? confirmed[id]?.state ?? "unknown" : live.state) }
        for (id, var old) in activity where next[id] == nil && result.errors[old.sourceID] != nil {
            // A failed or slow status check is not evidence that a turn ended:
            // keep the last confirmed state for a while, then say it is unavailable.
            if let last = confirmed[id], now.timeIntervalSince(last.at) < Self.liveGrace { next[id] = old; continue }
            old.state = "unknown"; next[id] = old
        }
        for (id, run) in conversations {
            next.removeValue(forKey: id)
            if planning.ticket(id)?.implementation != nil {
                next.removeValue(forKey: run.session.sourceID + ":" + (run.providerSessionID ?? run.session.sessionID))
            }
        }
        let previousActivity = activity
        // A card whose status was unavailable resumes from its last confirmed state.
        func before(_ id: String) -> String? {
            guard let previous = previousActivity[id]?.state else { return nil }
            return previous == "unknown" ? confirmed[id]?.state : previous
        }
        for (id, live) in next where live.state == "running" && before(id) != "running" { externalRuns[id] = UUID().uuidString }
        if activity != next { activity = next }
        // Unavailable status is not a finished turn, so it neither files the card
        // under Needs you nor sends "finished"; the next confirmed state decides.
        for id in previousActivity.keys where before(id) == "running" && !["running", "unknown"].contains(next[id]?.state ?? "") {
            let ticket = planning.tickets.first { plan in
                guard let execution = plan.implementation else { return false }
                return execution.executor.session.sourceID + ":" + execution.providerSessionID == id
            }
            move(ticket?.id ?? id, .attention)
            if next[id]?.state == "idle", let run = externalRuns[id], let session = sessions.first(where: { $0.id == (ticket?.id ?? id) }) {
                notifications.record(key: "external:" + run, sessionID: session.id, title: session.title, kind: "finished")
            }
        }
        externalRuns = externalRuns.filter { ["running", "unknown"].contains(next[$0.key]?.state ?? "") }
        liveConfirmed = liveConfirmed.filter { next[$0.key] != nil }
        if modelCatalogs != result.models { modelCatalogs = result.models }
        let currentError = result.errors.values.sorted().joined(separator: " · ")
        if activityError != currentError { activityError = currentError }
        var indexes = Dictionary(uniqueKeysWithValues: sessions.enumerated().map { ($0.element.id, $0.offset) })
        for item in result.sessions {
            if let index = indexes[item.id] {
                let item = item.keepingSettings(of: sessions[index])
                if sessions[index].title != item.title || sessions[index].model != item.model || sessions[index].effort != item.effort || sessions[index].speed != item.speed || sessions[index].ultracode != item.ultracode {
                    sessions[index].title = item.title; sessions[index].model = item.model
                    sessions[index].effort = item.effort; sessions[index].speed = item.speed; sessions[index].ultracode = item.ultracode
                }
            }
            else { indexes[item.id] = sessions.count; sessions.append(item) }
        }
        if let selected = selected,!selected.isCloud, let live = activityFor(localSource(for: selected.id) ?? selected) { children = live.children }
        if previousActivity != next { sharing.localChanged() }
        if Set(previousActivity.keys) != Set(next.keys) { cloud.worker.scan() }
        planning.drain()
    }
    func loadChildren(_ s: CampSession) {
        childrenTask?.cancel();childrenTask=nil
        let requestID=UUID();childrenRequestID=requestID
        if subagentsParent?.id != s.id {children = activity[s.id]?.children ?? []}
        subagentsParent = s; childrenLoading = true
        if s.isCloud {
            childrenTask=Task {
                defer {if childrenRequestID==requestID{childrenLoading=false;childrenTask=nil}}
                do {
                    guard let remote=cloudSessions[s.id] else{throw CampCloudError.invalidResponse}
                    let result:CloudChildHistoryList
                    if let cloudChildReader {result=try await cloudChildReader(remote)} else {
                        result=try await cloud.childHistories(session:remote,onCached:{[weak self] saved in
                            guard let self,self.childrenRequestID==requestID,self.subagentsParent?.id==s.id else{return}
                            self.children=saved.displayChildren;self.subagentCounts[s.id]=saved.displayChildren.count
                        })
                    }
                    guard childrenRequestID==requestID,subagentsParent?.id==s.id else{return}
                    guard result.valid(parent:remote.id) else{throw CampCloudError.invalidResponse}
                    children=result.displayChildren;subagentCounts[s.id]=children.count
                    if result.cachedAt != nil {showBanner("Offline · Showing saved subagents",tone:.info)}
                    else if banner=="Offline · Showing saved subagents" {banner=""}
                } catch {if childrenRequestID==requestID{
                    if !childHistoryTransportUnavailable(error) {children=[];selectedChildID=nil}
                    banner=error.localizedDescription
                }}
            }
            return
        }
        if s.provider == "Codex", let live = activityFor(s) {
            children = live.children; subagentCounts[s.id] = children.count; childrenLoading = false; return
        }
        childrenTask=Task {
            defer {if childrenRequestID==requestID{childrenLoading = false;childrenTask=nil}}
            do {
                let input = try JSONSerialization.data(withJSONObject: ["session": object(s), "live": activity[s.id]?.state == "running"])
                let result = try decoder.decode(ChildrenResult.self, from: await Bridge.call("children", input: input))
                if subagentsParent?.id == s.id,childrenRequestID==requestID { children = result.children; subagentCounts[s.id] = children.count }
            } catch {if childrenRequestID==requestID{banner = error.localizedDescription}}
        }
    }
    // A card's subagents: the live ones while it runs, otherwise the count from
    // the last time its list loaded. A count never seen reads as none.
    func subagentCount(_ s: CampSession) -> Int {
        if let live = activityFor(s)?.children, !live.isEmpty { return live.count }
        return subagentCounts[(s.isCloud ? s : executionSource(s) ?? s).id] ?? 0
    }
    func openSubagents(_ s: CampSession) { open(s); revealSubagents = true }
    // A running turn owns the card's column until it finishes.
    func canMoveStage(_ s: CampSession) -> Bool { !isBusy(s) }
    // Plans still planning follow their steps; people choose every other card's column.
    func canChooseStage(_ s: CampSession) -> Bool { !s.isSharedPlan && s.provider != "Planning" }
    func stageMoveBlock(_ s: CampSession, to stage: Stage) -> StageMoveBlock? {
        StageMoveBlock.check(from: self.stage(s), to: stage, choosable: canChooseStage(s), locked: !canMoveStage(s))
    }
    // A dragged card carries its ID as text. A drop checks it against the
    // menus' rules again, since a turn may have started mid-drag, and text
    // dragged in from elsewhere does nothing.
    static let cardDragPrefix = "capybara-camp-card:"
    // SwiftUI reports no cancelled drag, so the card is forgotten once the
    // mouse button comes up; a drop reads its own payload.
    func beginCardDrag(_ session: CampSession) {
        draggedCard = session
        cardDragWatch?.cancel()
        cardDragWatch = Task { [weak self] in
            repeat { try? await Task.sleep(for: .milliseconds(150)) } while !Task.isCancelled && NSEvent.pressedMouseButtons & 1 != 0
            guard !Task.isCancelled else { return }
            self?.draggedCard = nil
        }
    }
    @discardableResult func dropCard(_ payload: String, on stage: Stage) -> Bool {
        draggedCard = nil
        guard payload.hasPrefix(Self.cardDragPrefix) else { return false }
        let id = String(payload.dropFirst(Self.cardDragPrefix.count))
        guard let session = sessions.first(where: { $0.id == id }) else { return false }
        if let block = stageMoveBlock(session, to: stage) {
            if let reason = block.reason { showBanner(reason, tone: .info) }
            return false
        }
        move(id, stage); return true
    }
    func move(_ id: String, _ stage: Stage) {
        guard let session = sessions.first(where: { $0.id == id }), !isBusy(session) else { return }
        if session.isPlan { planning.moveImplementation(id, stage: stage); return }
        if let remote = cloudSessions[id] {
            Task { do { try await cloud.queueStage(session: remote, stage: stage); stages[id] = stage }
                catch { banner = error.localizedDescription } }
            return
        }
        stages[id] = stage
        saveStages()
    }
    func saveStages() {
        if let data = try? JSONEncoder().encode(stages) {
            let url = stateDirectory.appendingPathComponent("board.json")
            do {
                try data.write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            } catch { banner = "Could not save this board change: " + error.localizedDescription }
        }
    }
    func applyImport(_ result: ImportResult) {
        hasImportedSessions = true
        let failedRoots = Set(result.failedRoots ?? [])
        self.failedRoots = failedRoots
        let importedIDs = Set(result.sessions.map(\.id))
        // A temporary read failure must not remove chats or interrupt the open one.
        let retained = sessions.filter { !$0.isCloud && !importedIDs.contains($0.id) &&
            ($0.isPlan || failedRoots.contains($0.root) || $0.id == selectedID || conversations[$0.id] != nil || moveTargets.contains($0.id)) }
        // Nor may a scan that read no settings wipe ones live activity filled in.
        let previous = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let imported = result.sessions.map { item in previous[item.id].map { item.keepingSettings(of: $0) } ?? item }
        let updated = (imported + retained + sessions.filter(\.isCloud)).sorted { $0.updated > $1.updated }
        deferredRemovals = Set(retained.filter { !$0.isPlan }.map(\.id))
        let indexChanged = sessions != updated || sources != result.sources
        if sessions != updated { sessions = updated }
        var updatedSources = result.sources
        for old in sources where failedRoots.contains(old.root) {
            updatedSources.removeAll { $0.id == old.id }
            updatedSources.append(old)
        }
        if sources != updatedSources { sources = updatedSources }
        notifications.prune(scope: nil, allowed: Set(updated.filter { !$0.isCloud }.map(\.id)))
        if indexChanged { sharing.localChanged(); scheduleIndexSave() }
        importError = result.errors.joined(separator: " · ")
        checkPlanningSources(); planning.drain()
        codexWatch.observe(sources)
        if selectedID == nil { selectedID = sessions.first?.id }
        observeHistory()
        if notifications.pendingOpen != nil { Task { await openPendingNotification() } }
        recoverSessionMoves(); checkAccounts()
    }
    // Starts the live feed, or asks it to re-read every profile and look for
    // new ones. The plain scan runs only when the feed cannot start.
    func refresh() {
        if feed.running { feed.refresh(); return }
        if !hasImportedSessions {
            // Show automatically found profiles without waiting for a large
            // transcript library to finish its initial snapshot.
            Task {
                if let data = try? await Bridge.call("discover"), !hasImportedSessions,
                   let discovery = try? decoder.decode(ProfileDiscovery.self, from: data) {
                    applyProfileDiscovery(discovery.sources)
                }
            }
        }
        feed.start()
    }
    func scanOnce() {
        guard !scanning else { refreshPending = true; return }
        scanning = true; fallbackScanning = true
        Task {
            defer {
                scanning = false; fallbackScanning = false
                if refreshPending { refreshPending = false; scanOnce() }
            }
            do {
                // Large profile libraries are decoded off the UI thread.
                let result = try await Task.detached {
                    try JSONDecoder().decode(ImportResult.self, from: await Bridge.call("scan"))
                }.value
                applyImport(result)
                pollActivity()
                if view == "Chat" { loadHistory(silent: true) }
            } catch {
                importError = "Session sync unavailable: " + error.localizedDescription
            }
        }
    }
    // Live cards whose title, model and settings come from activity keep
    // them when the feed resends the stored row.
    private func liveOverlay() -> [String: CampSession] {
        let allowed = Set(sources.map(\.id))
        let live = polledActivity.sessions + codexActivity.sessions.filter { allowed.contains($0.sourceID) }
        return Dictionary(live.map { ($0.id, $0) }, uniquingKeysWith: { _, second in second })
    }
    private func indexedSession(_ id: String) -> CampSession? {
        if sessionIndexRevision != sessionsRevision {
            sessionIndex = Dictionary(sessions.enumerated().map { ($0.element.id, $0.offset) }, uniquingKeysWith: { first, _ in first })
            sessionIndexRevision = sessionsRevision
        }
        return sessionIndex[id].map { sessions[$0] }
    }
    func applyFeed(_ diff: SessionFeedDiff) {
        pendingFeed.add(diff, overlay: liveOverlay(), current: indexedSession)
        scheduleFeedApply()
    }
    // True when no diff is waiting or being merged; tests wait on this.
    var feedSettled: Bool { pendingFeed.isEmpty && !feedMerging && feedApply == nil }
    private func scheduleFeedApply() {
        guard !pendingFeed.isEmpty, !feedMerging else { return }
        let now = ContinuousClock.now
        let interval: Duration = pendingFeed.structural ? .milliseconds(250) : .seconds(1)
        let due = feedApplied.map { max(now, $0 + interval) } ?? now
        if due <= now { feedApply?.cancel(); feedApply = nil; feedApplyDue = nil; flushFeed(); return }
        if let scheduled = feedApplyDue, scheduled <= due { return }
        feedApply?.cancel(); feedApplyDue = due
        feedApply = Task { [weak self] in
            try? await Task.sleep(until: due, clock: .continuous)
            guard let self, !Task.isCancelled else { return }
            self.feedApply = nil; self.feedApplyDue = nil; self.flushFeed()
        }
    }
    private func flushFeed() {
        guard !pendingFeed.isEmpty, !feedMerging else { return }
        let batch = pendingFeed, base = sessions, revision = sessionsRevision, epoch = feedEpoch
        pendingFeed = SessionFeedBatch(); feedApplied = .now; feedMerging = true
        let keep = Set([selectedID].compactMap { $0 } + Array(conversations.keys)).union(moveTargets)
        let roots = batch.status.map { Set($0.failedRoots) } ?? failedRoots
        // The merge, sort and index run off the main thread.
        Task.detached(priority: .userInitiated) { [weak self] in
            let merged = SessionFeedMerge.apply(batch, to: base, keep: keep, failedRoots: roots)
            await self?.finishFeed(batch, merged, revision: revision, epoch: epoch, keep: keep, failedRoots: roots)
        }
    }
    private func finishFeed(_ batch: SessionFeedBatch, _ merged: SessionFeedMerge.Result, revision: Int, epoch: Int, keep: Set<String>, failedRoots roots: Set<String>) {
        feedMerging = false
        defer { scheduleFeedApply() }
        guard epoch == feedEpoch else { return }
        // Another path changed the cards meanwhile; merge again on top of it.
        let result = revision == sessionsRevision ? merged : SessionFeedMerge.apply(batch, to: sessions, keep: keep, failedRoots: roots)
        deferredRemovals.subtract(batch.upserts.keys); deferredRemovals.subtract(result.removed.map(\.id)); deferredRemovals.formUnion(result.kept)
        if result.changed { sessions = result.sessions }
        sessionIndex = result.index; sessionIndexRevision = sessionsRevision
        if let status = batch.status {
            failedRoots = roots
            var updatedSources = status.sources
            for old in sources where roots.contains(old.root) {
                updatedSources.removeAll { $0.id == old.id }
                updatedSources.append(old)
            }
            let profilesChanged = Set(sources.map(\.id)) != Set(updatedSources.map(\.id))
            if sources != updatedSources { sources = updatedSources }
            let error = status.errors.joined(separator: " · ")
            if importError != error { importError = error }
            if profilesChanged { codexWatch.observe(sources); pollActivity() }
        }
        guard result.changed else { return }
        let touched = Set(batch.upserts.keys).union(result.removed.map(\.id))
        if !result.removed.isEmpty || result.added {
            if !result.removed.isEmpty { notifications.prune(scope: nil, allowed: Set(sessions.filter { !$0.isCloud }.map(\.id))) }
            checkPlanningSources(); planning.drain()
        }
        if sharing.shares.contains(where: { touched.contains($0.local.id) }) { sharing.localChanged() }
        if let selectedID, touched.contains(selectedID) { historyChanged() }
        scheduleIndexSave()
    }
    // The saved index lets the next launch show cards before the feed's
    // snapshot. It is written at most every 30 s, and on quit.
    private func scheduleIndexSave() {
        guard indexSave == nil else { return }
        let wait = indexSavedAt.map { max(0, 30 - Date().timeIntervalSince($0)) } ?? 0
        indexSave = Task { [weak self] in
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard let self, !Task.isCancelled else { return }
            self.indexSave = nil
            await self.saveIndexNow()
        }
    }
    private func saveIndexNow() async {
        indexSavedAt = Date()
        let snapshot = ImportResult(sessions: sessions.filter { !$0.isCloud && !$0.isPlan }, sources: sources, errors: [])
        await LocalSessionIndex.shared.save(snapshot, directory: stateDirectory)
    }
    func flushSessionIndex() async {
        guard let pending = indexSave else { return }
        pending.cancel(); indexSave = nil
        await saveIndexNow()
    }
    func open(_ session: CampSession) {
        if revealSubagents { revealSubagents = false }
        if cloud.live.sessionID.map({ "camp:" + $0 }) != session.id { cloud.live.stop() }
        sharedPlanResult = nil
        reviewingPlan = nil
        planNavigation = nil
        selectedChildID = nil
        childrenTask?.cancel();childrenTask=nil
        childrenRequestID=UUID();childrenLoading=false;subagentsParent=nil
        notificationPlanVersion = nil; notificationMessageID = nil
        if selectedID != session.id {
            if let previous = selectedID { drafts[previous] = draft }
            draft = drafts[session.id] ?? ""
            messages = []; historyTotal = 0; historyLimit = 120; banner = ""
        }
        selectedID = session.id; children = activityFor(session)?.children ?? []; view = "Chat"
        if session.isSharedPlan {
            sharedPlanning.open(String(session.id.dropFirst(session.id.hasPrefix("camp-plan-draft:") ? 16 : 10)))
            transcriptWatch.stop(); return
        }
        if let run = conversation(session) { messages = run.messages; banner = run.notice }
        observeHistory(); loadHistory()
    }
    func applyHistory(_ result: Transcript, sessionID: String) {
        guard selectedID == sessionID, runningID == nil else { return }
        if messages != result.messages { messages = result.messages }
        if historyTotal != result.total { historyTotal = result.total }
    }
    func loadHistory(more: Bool = false, silent: Bool = false) {
        guard let s = selected, !s.isSharedPlan, s.provider != "Planning", runningID == nil else { return }
        if let execution = planning.ticket(s.id)?.implementation {
            if more { historyLimit += 120 }
            if !silent { messages = Array(execution.messages.suffix(historyLimit)); historyTotal = execution.messages.count }
            guard execution.providerSessionCreated, !silent || historyRequestID == nil, let source = executionSource(s) else { loading = false; return }
            let generation = UUID(), limit = historyLimit
            readGeneration = generation; historyRequestID = s.id
            if !silent { loading = true }
            Task {
                defer {
                    if readGeneration == generation {
                        loading = false; historyRequestID = nil
                        if historyDirty { historyDirty = false; historyChanged() }
                    }
                }
                do {
                    let result: Transcript
                    if let implementationTranscriptReader { result = try await implementationTranscriptReader(source, limit) }
                    else {
                        let input = try JSONSerialization.data(withJSONObject: ["session": object(source), "limit": limit])
                        result = try decoder.decode(Transcript.self, from: await Bridge.call("transcript", input: input))
                    }
                    guard readGeneration == generation, planning.ticket(s.id)?.implementation?.id == execution.id else { return }
                    if !result.messages.isEmpty { applyHistory(result, sessionID: s.id) }
                } catch { if readGeneration == generation && !silent { banner = error.localizedDescription } }
            }
            return
        }
        if let remote = cloudSessions[s.id] { loadCloudHistory(remote, more: more, silent: silent); return }
        guard !silent || historyRequestID == nil else { return }
        if more { historyLimit += 120 }
        let generation = UUID(); readGeneration = generation; historyRequestID = s.id
        if !silent { loading = true }
        let limit = historyLimit
        Task {
            defer {
                if readGeneration == generation {
                    loading = false; historyRequestID = nil
                    if historyDirty { historyDirty = false; historyChanged() }
                }
            }
            do {
                let input = try JSONSerialization.data(withJSONObject: ["session": object(s), "limit": limit])
                let result = try decoder.decode(Transcript.self, from: await Bridge.call("transcript", input: input))
                guard readGeneration == generation else { return }
                applyHistory(result, sessionID: s.id)
            } catch { if readGeneration == generation && !silent { banner = error.localizedDescription } }
        }
    }
    private func loadCloudHistory(_ session: CloudSession, more: Bool, silent: Bool) {
        let id = "camp:" + session.id
        if let scope = cloud.scope, let client = cloud.client, let credential = cloud.credential {
            cloud.live.watch(session: session, scope: scope, client: client, credential: credential)
        }
        if silent && historyRequestID != nil { return }
        let generation = UUID(); readGeneration = generation; historyRequestID = id
        if !silent { loading = true }
        Task {
            defer { if readGeneration == generation { loading = false; historyRequestID = nil } }
            if !more && messages.isEmpty {
                let cached = await cloud.cachedTranscript(session: session)
                if readGeneration == generation { messages = cached.map { $0.displayMessage(author: cloud.actorLabel) } }
            }
            do {
                let page = try await cloud.transcript(session: session, before: more ? (cloudHistoryBefore[id] ?? 0) : 0, revision: more ? (cloudHistoryRevision[id] ?? 0) : 0)
                guard readGeneration == generation, selectedID == id else { return }
                let combined = more ? (cloudHistory[id] ?? []) + page.messages : page.messages
                let unique = Dictionary(combined.map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.revision > b.revision ? a : b })
                let ordered = unique.values.filter { !$0.removed }.sorted { $0.ordinal < $1.ordinal }
                cloudHistory[id] = ordered; cloudHistoryBefore[id] = page.before; cloudHistoryRevision[id] = page.revision
                remoteHasMore = page.hasMore; messages = ordered.map { $0.displayMessage(author: cloud.actorLabel) }
                cloud.live.acknowledge(ordered)
                historyTotal = messages.count + (page.hasMore ? 1 : 0)
            } catch { if readGeneration == generation && !silent { banner = error.localizedDescription } }
        }
    }
    func object(_ s: CampSession) -> [String: Any] { (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(s))) as? [String: Any] ?? [:] }
    func attachmentAccess(session: CampSession, message: Message, child: ChildSession? = nil, revision: Int64? = nil) -> AttachmentAccess? {
        if let remote = cloudSessions[session.id], let scope = cloud.scope {
            let version = revision ?? cloudHistoryRevision[session.id] ?? 0
            guard version > 0 else { return nil }
            let identity = "\(scope.key):\(remote.id):\(remote.permissionRevision):\(child?.id ?? "main"):\(version)"
            return AttachmentAccess(id: identity) { [weak self] attachment in
                guard let self else { throw CancellationError() }
                return try await self.cloud.attachmentBytes(CampAttachmentSelection(session: remote, childId: child?.id,
                    revision: version, messageId: message.id, attachment: attachment))
            }
        }
        guard !session.isCloud, let local = executionSource(session) else { return nil }
        return AttachmentAccess(id: "\(local.id):\(local.root):\(child?.id ?? "main")") { attachment in
            var source: LocalChildHistorySource?
            if let child {
                let catalog = try await ChildHistoryBridge.catalog(local)
                guard let selected = catalog.sources.first(where: { $0.localID == child.id }) else { throw CampError.message("This subagent is no longer available") }
                source = selected
            }
            return try await TranscriptAttachmentReader.read(session: local, child: source, messageID: message.id, attachment: attachment)
        }
    }
    func send() {
        guard let s = selected, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !preparingPrompts.contains(s.id) else { return }
        let references: [SessionReference]
        do { references = s.isPlan ? try implementationReferences(s, adding: mentions.references(for: s.id)) : mentions.references(for: s.id) }
        catch { banner = error.localizedDescription; return }
        if s.backend != nil && !references.isEmpty { banner = ModelProviders.attachedSessionsRefusal; return }
        if let remote = cloudSessions[s.id] {
            let text = draft, model = modelChoices[s.id] ?? remote.model, choice = tuning(s)
            preparingPrompts.insert(s.id)
            Task {
                defer { preparingPrompts.remove(s.id) }
                do {
                    guard references.allSatisfy({ $0.scope == cloud.scope?.key && $0.cloud != nil }) else { throw CampError.message("Share local sources with this Camp before attaching them to a shared request") }
                    try mentions.record(references)
                    try await cloud.queuePrompt(session: remote, text: text, model: model, tuning: choice, sources: references.compactMap(\.cloud))
                    if selectedID == s.id && draft == text { draft = "" }
                    try mentions.clear(references, for: s.id)
                }
                catch { banner = error.localizedDescription }
            }
            return
        }
        guard conversation(s) == nil else { return }
        guard activityFor(s) == nil else { banner = "This session is open in \(s.provider). Close it there before sending from Camp."; return }
        let prompt = draft
        let model = modelChoices[s.id] ?? (s.isPlan ? s.model : ""), choice = tuning(s)
        if references.isEmpty { if start(s, prompt: prompt, model: model, tuning: choice) { draft = "" }; return }
        preparingPrompts.insert(s.id)
        Task {
            defer { preparingPrompts.remove(s.id) }
            do {
                let contexts = try await resolveContexts(references, destination: s)
                if start(s, prompt: prompt, model: model, tuning: choice, contexts: contexts, references: references) {
                    if selectedID == s.id && draft == prompt { draft = "" }
                    try mentions.clear(references, for: s.id)
                }
            } catch { banner = error.localizedDescription }
        }
    }
    func conversation(_ session: CampSession) -> LocalConversation? {
        if session.isCloud, let binding = sharing.shares.first(where: { "camp:" + $0.id == session.id }) { return conversations[binding.local.id] }
        return conversations[session.id]
    }
    func pauseQueue(_ id: String, _ pause: Bool) {
        if pause { enabledQueues.remove(id) } else { enabledQueues.insert(id) }
    }
    @discardableResult
    func start(_ s: CampSession, prompt: String, model: String, tuning: ModelTuning, queuedID: String? = nil,
               history: [Message]? = nil, contexts: [SessionContext] = [], references: [SessionReference] = [], notifyCompletion: Bool = true, localTools: Bool = true, completion: ((ConversationResult) -> Void)? = nil) -> Bool {
        let s = planning.ticket(s.id)?.session ?? s
        // Local tool grants belong to this Mac's owner. A teammate's shared
        // request keeps the read-only chat runtime it was approved under.
        let execution = localTools ? planning.ticket(s.id)?.implementation : nil
        let grant = localTools ? sessionPermissions.grants[s.id] : nil
        let permissions = grant?.settings ?? execution?.executor.permissions
        let fingerprint = grant?.context.fingerprint ?? execution?.context.fingerprint ?? ""
        guard sessionPermissions.error.isEmpty else { banner = sessionPermissions.error; return false }
        if let queuedID, let queued = queuedPrompts.first(where: { $0.id == queuedID }), queued.permissionRevision != permissionRevision(s) {
            banner = "Permissions changed after this prompt was queued. Review and queue it again."; return false
        }
        guard !s.isCloud, !s.isSharedPlan, s.provider != "Planning", conversations[s.id] == nil, !movingSessions.contains(s.id) else { banner = "This session already has a running turn"; return false }
        guard activityFor(s) == nil else { banner = "Close this session in \(s.provider) before sending from Camp"; return false }
        // A queued resend keeps the attempt id it already had.
        let queued = queuedID.flatMap { id in queuedPrompts.first { $0.id == id } }
        let attempt = queued?.attemptID ?? UUID().uuidString.lowercased()
        // Camp's own chat turns may continue on another account. A model's own
        // limit is kept under the model the turn runs.
        let limitModel = model.isEmpty ? s.model : model
        let turn = completion == nil && execution == nil && localTools && continuesOnOtherAccounts(s)
            ? AccountTurn(prompt: prompt, model: model, limitModel: limitModel, tuning: tuning, attemptID: attempt, queueID: queuedID, references: references,
                          permissionRevision: queued?.permissionRevision ?? permissionRevision(s)) : nil
        // Move first only when another account is free; otherwise the provider
        // decides, since credits or overage may still cover the turn.
        if let turn, let block = autoContinue.block(s.sourceID, sources: sources, model: limitModel), let source = sources.first(where: { $0.id == s.sourceID }),
           autoContinue.target(from: source, sources: sources, model: limitModel, busy: { profileBusy($0) }) != nil {
            return continueBeforeSending(s, block: block, turn: turn)
        }
        guard conversations.count + planning.activeCount + cloud.worker.activePlanningCount < 4, !planning.uses(s.provider), !cloud.worker.usesPlanningProvider(s.provider), !conversations.values.contains(where: { $0.session.provider == s.provider && $0.session.root == s.root }) else {
            banner = "This profile is busy. Queue the prompt or wait for its current turn"; return false
        }
        do { try mentions.record(references) } catch { banner = error.localizedDescription; return false }
        let prior = history ?? (selectedID == s.id && !messages.isEmpty ? messages : execution.map { Array($0.messages.suffix(240)) } ?? [])
        if execution != nil && !planning.beginImplementation(s.id, attempt: attempt, prompt: prompt, model: model, tuning: tuning, permissions: permissions, permissionFingerprint: fingerprint) {
            banner = "Review the implementation before starting another turn"; return false
        }
        let run = LocalConversation(session: s, history: prior, prompt: prompt, queueID: queuedID, references: references, promptID: attempt)
        if execution != nil {
            run.sessionCreated = { [weak self, weak run] id in
                guard let self else { return }
                if !self.planning.bindImplementationSession(s.id, attempt: attempt, providerID: id) { run?.stop() }
            }
        }
        var waitingForApproval = false
        var notifiedApprovals = Set<String>()
        run.meterChanged = { [weak self] meter in self?.autoContinue.record(meter, sourceID: s.sourceID) }
        run.changed = { [weak self, weak run] in
            guard let self, let run, self.conversations[s.id]?.id == run.id else { return }
            let waiting = !run.approvals.isEmpty
            if waiting != waitingForApproval { waitingForApproval = waiting; self.filterRevision += 1; self.sharing.localChanged(); self.objectWillChange.send() }
            for approval in run.approvals where notifiedApprovals.insert(approval.id).inserted {
                self.notifications.record(key: "approval:" + approval.id, sessionID: s.id, title: s.title, kind: "attention")
            }
            notifiedApprovals.formIntersection(run.approvals.map(\.id))
            if !run.steering, let restored = run.takePendingSteer() { self.restoreDraft(restored, for: s.id) }
            if self.view == "Chat", let selected = self.selected, self.conversation(selected)?.id == run.id {
                if self.messages != run.messages { self.messages = run.messages }
                if self.banner != run.notice { self.banner = run.notice }
                self.objectWillChange.send()
            }
        }
        run.didAccept = { [weak self, weak run] in
            guard let self else { return }
            if execution != nil && !self.planning.startedImplementation(s.id, attempt: attempt) { run?.stop() }
            self.autoContinue.abandonPlanned(from: s.id)
            guard let queuedID else { return }
            if let index = self.queuedPrompts.firstIndex(where: { $0.id == queuedID }) {
                self.queuedPrompts[index].state = "running"; self.saveQueue()
            }
        }
        run.completed = { [weak self, weak run] result in
            guard let self, let run, self.conversations[s.id]?.id == run.id else { return }
            if let limit = result.limit { self.autoContinue.record(limit, sourceID: s.sourceID, model: limitModel) }
            if let turn, self.continueAfterTurn(s, run: run, result: result, turn: turn) { return }
            if result.state == "failed", result.message == "This session moved to another account. Continue it there" { self.finishStrandedMove(s) }
            if !result.accepted, result.state != "completed", queuedID == nil, completion == nil {
                self.restoreDraft(prompt, for: s.id)
            }
            if let restored = run.takePendingSteer() { self.restoreDraft(restored, for: s.id) }
            let visible = self.selected.map { self.conversation($0)?.id == run.id } ?? false
            if visible {
                self.messages = run.messages
                self.showBanner(result.message, tone: result.state == "cancelled" ? .info : .error)
                self.offerMissingFolder(s, message: result.message)
            }
            if let execution, !self.planning.finishImplementation(s.id, executionID: execution.id, attempt: attempt, messages: run.messages, result: result) {
                self.banner = self.planning.error
            }
            self.conversations.removeValue(forKey: s.id); self.filterRevision += 1
            if result.state != "completed" { self.pauseQueue(s.id, true); self.markUncertainQueue(queuedID) }
            else if let queuedID { self.queuedPrompts.removeAll { $0.id == queuedID }; self.saveQueue() }
            self.move(s.id, .attention)
            if notifyCompletion, result.state != "cancelled" {
                self.notifications.record(key: "turn:" + attempt, sessionID: s.id, title: s.title,
                    kind: result.state == "completed" ? "finished" : "attention", messageID: run.messages.last(where: { $0.role == "assistant" })?.id)
            }
            if visible { self.loadHistory() }
            completion?(result)
            self.sharing.localChanged()
            self.cloud.worker.scan()
            self.planning.drain()
            if result.state == "completed" { self.runNextQueued(sessionID: s.id, history: Array(run.messages.suffix(240))) }
            self.resumeParkedQueues()
        }
        do {
            // Only a teammate's shared request runs without local tools.
            try run.start(prompt: prompt, model: model, tuning: tuning, contexts: contexts,
                mode: execution == nil && grant == nil ? .chat : .implementation, executionApproved: execution != nil || grant != nil,
                newSession: execution.map { !$0.providerSessionCreated } ?? false,
                executionContext: fingerprint, permissions: permissions, teammateRequest: !localTools, attemptID: attempt, makeProcess: conversationProcess)
            // Only a composer send consumed this session's draft; queued, worker
            // and plan turns must not erase what the user is typing.
            let composerSend = queuedID == nil && completion == nil
            conversations[s.id] = run; if composerSend { drafts[s.id] = nil }; filterRevision += 1
            sharing.localChanged()
            if selectedID == s.id { readGeneration = UUID(); loading = false; historyRequestID = nil; historyDirty = false; messages = run.messages; banner = "" }
            return true
        } catch {
            if let execution { _ = planning.finishImplementation(s.id, executionID: execution.id, attempt: attempt, messages: [], result: ConversationResult(state: "failed", message: error.localizedDescription, accepted: false)) }
            pauseQueue(s.id, true)
            let composerSend = queuedID == nil && completion == nil
            if selectedID == s.id { if composerSend { draft = prompt }; banner = error.localizedDescription; offerMissingFolder(s, message: banner) } else if composerSend { drafts[s.id] = prompt }
            if let missing = error as? ModelProviderKeyMissing { showMissingKey(missing) }
            return false
        }
    }
    // The helper won't resume a session whose project folder moved or was
    // deleted. Offer to show the closest folder that still exists, so the
    // project can be put back where the session expects it.
    func offerMissingFolder(_ s: CampSession, message: String) {
        guard message.contains("project folder"), s.cwd.hasPrefix("/"), !FileManager.default.fileExists(atPath: s.cwd) else { return }
        var parent = URL(fileURLWithPath: s.cwd).deletingLastPathComponent()
        while parent.path != "/" && !FileManager.default.fileExists(atPath: parent.path) { parent.deleteLastPathComponent() }
        let folder = parent.path
        bannerAction = CampBannerAction(message: message, title: "Show in Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder) }
    }
    func stop() {
        if let s = selected, controlsCloudTurn(s), let remote = cloudSessions[s.id], let head = cloud.live.head {
            Task { await cloud.cancelRunning(session:remote,head:head) }; return
        }
        guard let s = selected, let run = conversation(s) else { return }
        pauseQueue(run.session.id, true); run.stop()
    }
    func steerDraft() {
        guard let s = selected, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard mentions.references(for: s.id).isEmpty else { banner = "Queue this prompt to attach new context after the current turn"; return }
        if controlsCloudTurn(s), let remote = cloudSessions[s.id], let head = cloud.live.head {
            let text = draft, id = UUID().uuidString.lowercased()
            Task { do {
                try await cloud.queueControl(session:remote,head:head,value:CloudControlEnvelope(id:id,control:.init(type:"steer",id:id,text:text)))
                if selectedID == s.id, draft == text { draft = "" }
                else if drafts[s.id] == text { drafts[s.id] = nil }
            } catch { banner = error.localizedDescription } }
            return
        }
        guard let run = conversation(s) else { return }
        do { try run.steer(draft); draft = "" } catch { banner = error.localizedDescription }
    }
    func restoreControlDraft(_ text: String, for id: String) { restoreDraft(text,for:id) }
    private func restoreDraft(_ value: String, for id: String) {
        if selectedID == id { draft = draft.isEmpty ? value : value + "\n\n" + draft }
        else { let previous = drafts[id] ?? ""; drafts[id] = previous.isEmpty ? value : value + "\n\n" + previous }
    }
    func enqueueDraft() {
        guard let s = selected, !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if s.isCloud { send(); return }
        let choice = tuning(s)
        let references = mentions.references(for: s.id)
        queuedPrompts.append(QueuedPrompt(id: UUID().uuidString, sessionID: s.id, text: draft, model: modelChoices[s.id] ?? (s.isPlan ? s.model : ""), effort: choice.effort, speed: choice.speed, sources: references, permissionRevision: permissionRevision(s)))
        guard saveQueue() else { queuedPrompts.removeLast(); return }
        draft = ""; queuePaused = runningID != s.id && !movingSessions.contains(s.id)
        do { try mentions.clear(references, for: s.id) } catch { banner = error.localizedDescription }
    }
    func queued(_ s: CampSession) -> [QueuedPrompt] { queuedPrompts.filter { $0.sessionID == s.id && $0.state != "running" } }
    // Prompts Camp is sending, or moving to another account, can't be edited.
    static func queueLocked(_ item: QueuedPrompt) -> Bool { ["sending", "running", "moving"].contains(item.state) }
    @discardableResult
    func saveQueue() -> Bool {
        do {
            let url = stateDirectory.appendingPathComponent("queued-prompts.json")
            try JSONEncoder().encode(queuedPrompts).write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return true
        } catch { enabledQueues.removeAll(); banner = "Could not save the prompt queue: " + error.localizedDescription; return false }
    }
    func markUncertainQueue(_ activeQueueID: String?) {
        if let activeQueueID, let index = queuedPrompts.firstIndex(where: { $0.id == activeQueueID }) { queuedPrompts[index].state = "needsReview"; saveQueue() }
    }
    func editQueued(_ item: QueuedPrompt) {
        guard !Self.queueLocked(item) else { return }
        do {
            var references = mentions.references(for: item.sessionID)
            for ref in item.sources ?? [] { references.removeAll { $0.id == ref.id }; references.append(ref) }
            try mentions.set(references, for: item.sessionID)
        } catch { banner = error.localizedDescription; return }
        draft = draft.isEmpty ? item.text : draft + "\n\n" + item.text
        queuedPrompts.removeAll { $0.id == item.id }; saveQueue()
    }
    func removeQueued(_ item: QueuedPrompt) {
        guard !Self.queueLocked(item) else { return }
        queuedPrompts.removeAll { $0.id == item.id }; saveQueue()
    }
    func resumeQueue() { queuePaused = false; runNextQueued() }
    func runNextQueued(sessionID: String? = nil, history: [Message]? = nil) {
        guard let id = sessionID ?? selectedID, enabledQueues.contains(id), let s = sessions.first(where: { $0.id == id }), conversation(s) == nil, !movingSessions.contains(id), let item = queued(s).first else { return }
        guard item.state == "waiting" else { pauseQueue(s.id, true); banner = "Check the transcript before editing and resubmitting the unconfirmed prompt"; return }
        guard item.permissionRevision == permissionRevision(s) else { pauseQueue(s.id, true); banner = "Permissions changed after this prompt was queued. Review and queue it again."; return }
        guard activityFor(s) == nil else { pauseQueue(s.id, true); banner = "Close this session in \(s.provider) before resuming its Camp queue"; return }
        if parkContinuation(s, item) { return }
        if let index = queuedPrompts.firstIndex(where: { $0.id == item.id }) { queuedPrompts[index].state = "sending"; guard saveQueue() else { return } }
        guard enabledQueues.contains(s.id) else { return }
        let references: [SessionReference]
        do { references = s.isPlan ? try implementationReferences(s, adding: item.sources ?? []) : item.sources ?? [] }
        catch { markUncertainQueue(item.id); pauseQueue(s.id, true); banner = error.localizedDescription; return }
        // A prompt whose turn went out while the queue was off runs alone.
        func started(_ ok: Bool) {
            if ok, item.alone == true { pauseQueue(s.id, true) }
            else if !ok, let index = queuedPrompts.firstIndex(where: { $0.id == item.id }) { queuedPrompts[index].state = "waiting"; pauseQueue(s.id, true); saveQueue() }
        }
        if !references.isEmpty {
            Task {
                defer { resumeParkedQueues() }
                do {
                    let contexts = try await resolveContexts(references, destination: s)
                    guard enabledQueues.contains(s.id), queuedPrompts.contains(where: { $0.id == item.id && $0.state == "sending" }) else {
                        if let index = queuedPrompts.firstIndex(where: { $0.id == item.id }) { queuedPrompts[index].state = "waiting"; saveQueue() }; return
                    }
                    if parkContinuation(s, item) { return }
                    started(start(s, prompt: item.text, model: item.model, tuning: ModelTuning(effort: item.effort, speed: item.speed), queuedID: item.id, history: history, contexts: contexts, references: references))
                } catch { markUncertainQueue(item.id); pauseQueue(s.id, true); banner = error.localizedDescription }
            }
            return
        }
        started(start(s, prompt: item.text, model: item.model, tuning: ModelTuning(effort: item.effort, speed: item.speed), queuedID: item.id, history: history))
    }
    // A move's continuation whose profile another turn took meanwhile waits
    // for it instead of stopping the queue.
    private func parkContinuation(_ s: CampSession, _ item: QueuedPrompt) -> Bool {
        guard isContinuation(s, item), let source = sources.first(where: { $0.id == s.sourceID }), profileBusy(source, except: s.id) else { return false }
        if let index = queuedPrompts.firstIndex(where: { $0.id == item.id }), queuedPrompts[index].state != "waiting" { queuedPrompts[index].state = "waiting"; saveQueue() }
        parkedQueues.insert(s.id)
        return true
    }
    func pausePermissionQueue(_ id: String) { pauseQueue(id, true) }
    func addSource() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.showsHiddenFiles = true
        panel.message = "Choose a Codex home or Claude config folder containing saved sessions"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if banner == sourceError { banner = "" }
        sourceError = ""
        Task { do { _ = try await Bridge.call("add-source", input: Data(url.path.utf8)); refresh() } catch { sourceError = error.localizedDescription; banner = error.localizedDescription } }
    }
}

struct Mascot: View {
    var size: CGFloat = 48
    var body: some View {
        Group {
            if let image = NSImage(contentsOf: Bundle.main.url(forResource: "capybara", withExtension: "png")!) { Image(nsImage: image).resizable().scaledToFit() }
        }.frame(width: size, height: size)
    }
}
struct RootView: View {
    @ObservedObject var store: CampStore
    @ObservedObject var onboarding: CampOnboarding
    @Environment(\.openWindow) private var openWindow
    @State private var showCamp = false
    @FocusState private var notificationButtonFocused: Bool
    init(store: CampStore) { self.store = store; self.onboarding = store.onboarding }
    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(campInk.opacity(0.08)).frame(width: 1)
            VStack(spacing: 0) {
                header
                if !store.banner.isEmpty { CampBanner(store: store) }
                // Give every workspace the available content bounds. Intrinsic
                // minimum-size probing must not expand nested planning panes.
                GeometryReader { bounds in
                    Group {
                        if store.view == "Board" { BoardView(store: store) }
                        else if let selected = store.selected, selected.isSharedPlan { SharedPlanningWorkspace(store: store, planning: store.sharedPlanning, id: String(selected.id.dropFirst(selected.id.hasPrefix("camp-plan-draft:") ? 16 : 10))) }
                        else if let result = store.sharedPlanResult { SharedPlanningResultView(store: store, result: result) }
                        else if let id = store.selectedID, let plan = store.planning.ticket(id), plan.implementation == nil || store.reviewingPlan == id { PlanningWorkspace(store: store, planning: store.planning, id: id) }
                        else { ChatView(store: store) }
                    }.frame(width: bounds.size.width, height: bounds.size.height)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.disabled(store.notificationSheet).accessibilityHidden(store.notificationSheet)
        .foregroundStyle(campInk).background(campCream).tint(campGreen)
        .frame(minWidth: 1060, minHeight: 720)
        .onAppear {
            store.refresh(); store.startBackgroundObservation()
            AppDelegate.reopen = { openWindow(id: "camp") }
            AppDelegate.prepareToQuit = { [weak store] in
                AppDelegate.traceShutdown("stop observation"); store?.stopRuntimeObservation()
                AppDelegate.traceShutdown("save session index"); await store?.flushSessionIndex()
                AppDelegate.traceShutdown("save notifications"); await store?.notifications.flush()
                AppDelegate.traceShutdown("save shared planning"); await store?.sharedPlanning.flush()
            }
        }
        .campWindowBehavior()
        .overlay {
            if store.notificationSheet {
                ZStack(alignment: .topTrailing) {
                    Button { store.notificationSheet = false } label: {
                        campInk.opacity(0.08).frame(maxWidth: .infinity, maxHeight: .infinity).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityHidden(true)
                    CampNotificationsView(store: store, notices: store.notifications)
                        .frame(width: 430).padding(.top, 90).padding(.bottom, 65).padding(.trailing, 24)
                }.tint(campGreen).foregroundStyle(campInk)
            }
        }
        .overlay(alignment: .bottom) {
            if !store.notificationSheet { CampNotificationToast(store: store, notices: store.notifications).padding(.horizontal, 25).padding(.bottom, 43) }
        }
        .onChange(of: store.notificationSheet) { _, showing in
            if showing { store.notifications.dismissToast() } else { store.notificationProblem = nil; notificationButtonFocused = true }
        }
        .onChange(of: store.view) { _, value in store.observeHistory(); if value == "Chat" { store.loadHistory() } }
        .sheet(isPresented: $store.sourceSheet) { SourcesView(store: store).campWindowBehavior() }
        .sheet(isPresented: Binding(get: { onboarding.presented }, set: { if !$0 { onboarding.pause() } })) {
            CampOnboardingView(store: store, setup: onboarding, cloud: store.cloud, accounts: store.cloud.providerAccounts, git: store.cloud.gitConnections, projects: store.projects, notices: store.notifications).campWindowBehavior()
        }
        .onChange(of: onboarding.presented) { _, showing in if !showing && !onboarding.error.isEmpty { store.banner = onboarding.error } }
        .sheet(isPresented: $store.projectSheet) { CampProjectsView(store: store, local: store.projects, cloud: store.cloud).campWindowBehavior() }
        .sheet(item: $store.permissionSheet) { SessionPermissionsView(store: store, session: $0).campWindowBehavior() }
        .sheet(item: $store.newSessionSheet) { NewSessionView(store: store, draft: $0).campWindowBehavior() }
        .sheet(isPresented: $showCamp) { CampConnectionView(cloud: store.cloud, openSession: { store.openCampSession($0); showCamp = false }).campWindowBehavior() }
        .sheet(item: $store.shareSheet) { session in CampShareView(store: store, cloud: store.cloud, sharing: store.sharing, session: session).campWindowBehavior() }
        .sheet(item: $store.planPromotionSheet) { session in PlanPromotionView(store: store, localID: session.id).campWindowBehavior() }
        .sheet(item: $store.executionSheet) { session in RunLocationView(store:store,session:session).campWindowBehavior() }
        .sheet(item: $store.contextInspection) { value in ContextInspectionView(store: store, inspection: value).campWindowBehavior() }
        .onOpenURL { store.openContextLink($0) }
        .environment(\.openURL, OpenURLAction { url in
            if url.scheme == "capybara" { store.openContextLink(url); return .handled }
            return .systemAction
        })
    }
    var sidebar: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 9) { Mascot(size: 46); VStack(alignment: .leading, spacing: 2) { Text("Capybara").font(.system(size: 17, weight: .semibold)); Text("CAMP").font(.system(size: 10, weight: .semibold)).tracking(3).foregroundStyle(campMuted) } }
            ScrollView {
            VStack(alignment:.leading,spacing:22) {
            VStack(alignment: .leading, spacing: 5) {
                Text("YOUR CAMP").font(.system(size: 10, weight: .semibold)).tracking(1.4).foregroundStyle(campMuted).padding(.bottom, 8)
                sourceButton("All sessions", id: "all", icon: "square.grid.2x2", count: store.sessionCount("all"))
                sourceButton("Active now", id: "active", icon: "waveform.path", count: store.sessionCount("active"))
                sourceButton("Codex", id: "Codex", icon: "terminal", count: store.sessionCount("Codex"))
                sourceButton("Claude", id: "Claude", icon: "asterisk", count: store.sessionCount("Claude"))
            }
            VStack(alignment: .leading, spacing: 10) {
                ProjectSidebar(store: store, local: store.projects, cloud: store.cloud)
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("LOCAL PROFILES").font(.system(size: 10, weight: .semibold)).tracking(1.4).foregroundStyle(campMuted); Spacer()
                    Menu {
                        Button("Add profile folder…") { store.addSource() }
                        Button("Add a model provider…") { store.showModelProviders(adding: true) }
                    } label: { CampIconLabel(symbol: "plus") }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Add profile")
                }
                ForEach(store.sources) { source in
                    Button { store.showBoard(source: source.id) } label: {
                        HStack(alignment: .top, spacing: 7) {
                            // A model provider profile shows the Codex mark beside its own name.
                            if source.backend != nil { ProviderMark(provider: source.provider, size: 12, muted: true).padding(.top, 1) }
                            else { Circle().fill(source.provider == "Codex" ? campGreen : Color(hex: 0xBD815C)).frame(width: 6, height: 6).padding(.top, 5) }
                            VStack(alignment: .leading, spacing: 3) { Text(source.label).lineLimit(1); Text("\(source.count.formatted()) \(source.count == 1 ? "session" : "sessions")").font(.system(size: 10)).foregroundStyle(campMuted) }
                        }
                            .frame(maxWidth: .infinity, alignment: .leading).padding(7).background(store.sourceFilter == source.id ? campGreen.opacity(0.10) : .clear).clipShape(RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).font(.system(size: 12))
                        .help(source.backend.map { "Codex with \($0.providerName) · \(source.root)" } ?? source.root)
                        .contextMenu {
                            if source.provider == "Codex" { Button("New session") { store.newSession(source.id) } }
                            if source.backend != nil { Button("Model providers") { store.showModelProviders(profile: source.root) } }
                        }
                }
            }
            }
            }.frame(maxHeight:.infinity)
            VStack(alignment: .leading, spacing: 8) {
                let health = store.localHealth
                HStack(spacing: 7) {
                    if health.state == .syncing { ProgressView().controlSize(.mini).frame(width: 12, height: 12) }
                    else { Circle().fill(health.state == .ok ? campGreen : campWarning).frame(width: 6, height: 6) }
                    Text(health.title).font(.system(size: 11, weight: .medium))
                }
                if health.state == .problem {
                    CampErrorText(health.detail, size: 11).lineLimit(4).textSelection(.enabled).help(health.detail)
                    CampPlainButton { store.refresh() } label: { Text("Retry") }.font(.system(size: 11)).foregroundStyle(campGreen)
                } else {
                    Text(health.detail).font(.system(size: 11)).foregroundStyle(campMuted).fixedSize(horizontal: false, vertical: true)
                }
                CampConnectionStatusRow(cloud: store.cloud) { showCamp = true }
                CampPlainButton { store.sourceSheet = true } label: { Text("Manage sources") }.font(.system(size: 11)).foregroundStyle(campGreen)
            }.padding(14).background(.white.opacity(0.65)).clipShape(RoundedRectangle(cornerRadius: 12))
        }.padding(22).frame(width: 224).frame(maxHeight: .infinity).background(Color(hex: CampPalette.sidebar))
    }
    func sourceButton(_ title: String, id: String, icon: String, count: Int) -> some View {
        Button { store.showBoard(source: id) } label: {
            HStack {
                if id == "Codex" || id == "Claude" { ProviderMark(provider: id, size: 18) }
                else { Image(systemName: icon).frame(width: 18) }
                Text(title); Spacer(); Text(count.formatted()).font(.system(size: 10)).foregroundStyle(campMuted)
            }
                .font(.system(size: 12, weight: .medium)).padding(10).background(store.sourceFilter == id ? .white.opacity(0.9) : .clear).clipShape(RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
    var header: some View {
        VStack(alignment: .leading, spacing: 19) {
            HStack {
                VStack(alignment: .leading, spacing: 5) { Text(headerTitle).font(.system(size: 23, weight: .semibold)).lineLimit(1); Text(headerSubtitle).font(.system(size: 12)).foregroundStyle(campMuted) }
                Spacer()
                if store.view == "Chat", let selected=store.selected { ProjectAssignmentMenu(store:store,session:selected) }
                Button { store.newSession() } label: { Label("New session", systemImage: "plus") }.help("Start a Codex session in any profile (⌘N)").keyboardShortcut("n", modifiers: .command)
                Menu {
                    Button("Plan on this Mac", systemImage: "lightbulb") { store.newPlan(mode: .single, location: "Local") }
                    Button("Plan with comparison", systemImage: "bubble.left.and.bubble.right") { store.newPlan(mode: .comparison) }
                    Divider()
                    Button("Plan in Camp", systemImage: "person.2") { store.newSharedPlan(mode: .single) }.disabled(!store.sharedPlanning.ready || store.cloud.projects.isEmpty)
                    Button("Compare in Camp", systemImage: "person.2") { store.newSharedPlan(mode: .comparison) }.disabled(!store.sharedPlanning.ready || store.cloud.projects.isEmpty)
                } label: { Text("Plan") } primaryAction: { store.newPlan(mode: .single) }
                    .disabled(store.creatingPlan)
                if store.creatingPlan { ProgressView().controlSize(.small).accessibilityLabel("Preparing planning defaults") }
                CampConnectionButton(cloud: store.cloud) { showCamp = true }
                CampNotificationButton(notices: store.notifications) { store.notificationSheet = true }.campFocusable().focused($notificationButtonFocused)
            }
            HStack {
                HStack(spacing: 9) {
                    Text("View").font(.system(size: 12))
                    CampSegmentedControl(options: [("Board", "Board"), ("Chat", "Chat")], selection: $store.view).frame(width: 114)
                }
                Spacer()
                HStack { Image(systemName: "magnifyingglass"); TextField("Find a session or project", text: $store.search).textFieldStyle(.plain) }.font(.system(size: 12)).foregroundStyle(campMuted).padding(9).frame(width: 255).background(.white.opacity(0.8)).clipShape(RoundedRectangle(cornerRadius: 8))
                    // Results appear on the board, so searching from a chat opens it.
                    .onChange(of: store.search) { _, value in if !value.isEmpty && store.view != "Board" { store.view = "Board" } }
            }
        }.padding(25)
    }
    private var headerTitle: String {
        store.view == "Board" ? "Your Camp for big ideas" : store.selectedChild?.name ?? store.sharedPlanResult?.title ?? store.selected?.title ?? "Choose a session"
    }
    private var headerSubtitle: String {
        if store.view == "Board" && store.filtersActive { return "\(store.filtered.count.formatted()) of \(store.visibleSessions.count.formatted()) sessions · Filtered" }
        if store.view == "Board" { return "\(store.filtered.count.formatted()) \(store.filtered.count == 1 ? "session" : "sessions") · Pick up where you left off" }
        if store.selectedChild != nil { return "Subagent of \(store.selected?.title ?? "")" }
        if let plan = store.sharedPlanResult { return "Planning · " + planPrivacyLabel(plan.shared == true) }
        guard let selected = store.selected else { return "" }
        return "\(selected.displayProvider) · \(store.projectSummary(selected))"
    }
}

// The status card's Camp line: connected, working on it, or offline.
struct CampConnectionStatusRow: View {
    @ObservedObject var cloud: CampConnection
    let open: () -> Void
    var body: some View {
        // A failed sign-in leaves an error, but only a connected Camp can warn.
        let problem = cloud.signedIn && !cloud.error.isEmpty
        CampPlainButton(action: open) {
            HStack(spacing: 7) {
                Circle().fill(problem ? campWarning : cloud.status == "Connected to Camp" ? campGreen : campMuted).frame(width: 6, height: 6)
                Text(cloud.signedIn ? cloud.status : "No Camp connected").font(.system(size: 11, weight: .medium)).lineLimit(1)
            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
        }.help(problem ? cloud.error : "Open Camp settings")
    }
}

struct CampBanner: View {
    @ObservedObject var store: CampStore
    var body: some View {
        let tone = store.bannerTone
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: tone == .success ? "checkmark.circle" : tone == .info ? "info.circle" : "exclamationmark.triangle")
                .foregroundStyle(tone == .error ? campWarning : campGreen).accessibilityHidden(true)
            Text(store.banner).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let action = store.bannerAction, action.message == store.banner { Button(action.title) { action.perform() }.controlSize(.small) }
            Button { store.banner = "" } label: { Image(systemName: "xmark").frame(width: 28, height: 28).contentShape(Rectangle()) }
                .buttonStyle(.plain).campFocusable().help("Dismiss message").accessibilityLabel("Dismiss message")
        }
        .font(.system(size: 12)).padding(.horizontal, 14).padding(.vertical, 6)
        .background(tone == .error ? Color(hex: 0xF5E7D4) : campGreen.opacity(0.10))
        // Successes clear themselves; errors and notices wait to be dismissed.
        .task(id: store.banner) {
            guard store.bannerTone == .success else { return }
            let message = store.banner
            try? await Task.sleep(for: .seconds(4))
            if store.banner == message && store.bannerTone == .success { store.banner = "" }
        }
    }
}

struct BoardView: View {
    @ObservedObject var store: CampStore
    var body: some View {
        ScrollView(.horizontal) {
            HStack(alignment: .top, spacing: 15) {
                ForEach(Stage.allCases, id: \.self) { stage in BoardColumn(store: store, stage: stage) }
            }.padding(.horizontal, 25).padding(.bottom, 25)
        }
        .overlay {
            if store.sessions.isEmpty { VStack(spacing: 14) { Mascot(size: 120); Text(store.importing ? "Gathering your sessions…" : "Your camp is ready").font(.title3); Text("Add a local Codex or Claude folder to get started").foregroundStyle(campMuted); Button("Add a source") { store.addSource() } } }
            else if store.filtered.isEmpty {
                // Sessions exist but the search or a sidebar filter hides them all.
                VStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").font(.system(size: 22)).foregroundStyle(campMuted).accessibilityHidden(true)
                    Text(store.search.isEmpty ? "No sessions match these filters" : "No sessions match “\(store.search)”").font(.system(size: 15, weight: .medium))
                    Text("Clear the search and sidebar filters to see all sessions").font(.system(size: 12)).foregroundStyle(campMuted)
                    Button("Clear filters") { store.clearFilters() }.padding(.top, 4)
                }.padding(24).background(campCream, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }
}
struct BoardColumn: View {
    @ObservedObject var store: CampStore
    let stage: Stage
    @State private var count = 50
    // A card dragged over this column: it lands here, or the column says why not.
    @State private var drop: BoardDrop?
    var items: [CampSession] { store.boardSessions(stage) }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack { Circle().fill(stage.color).frame(width: 7, height: 7); Text(stage.rawValue).font(.system(size: 12, weight: .semibold)); Text(items.count.formatted()).font(.system(size: 10)).foregroundStyle(campMuted); Spacer() }.padding(.horizontal, 4)
            ScrollView {
                LazyVStack(spacing: 10) {
                    ForEach(items.prefix(count)) { s in
                        if s.isSharedPlan { SharedPlanningCard(store: store, planning: store.sharedPlanning, session: s) }
                        else if s.provider == "Planning" { PlanningCard(store: store, planning: store.planning, id: s.id) }
                        else { SessionCard(store: store, session: s) }
                    }
                    if items.count > count { Button("Show 50 more") { count += 50 }.font(.system(size: 11)).padding(8) }
                    if items.isEmpty && !store.filtered.isEmpty { VStack(spacing: 10) { Image(systemName: stage == .done ? "leaf" : "tray"); Text("Room for another capybara").font(.system(size: 11)) }.foregroundStyle(campMuted).padding(.vertical, 35).frame(maxWidth: .infinity) }
                }.padding(2)
            }
        }.padding(12).frame(width: 245).frame(maxHeight: .infinity)
            // Over the cards, so they don't shift while a drag is over the column.
            .overlay(alignment: .top) {
                if case .blocked(let reason) = drop {
                    Label(reason, systemImage: "lock").font(.system(size: 11)).foregroundStyle(campMuted)
                        .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 10).padding(.vertical, 7)
                        .background(campCream, in: RoundedRectangle(cornerRadius: 8)).padding(.horizontal, 10).padding(.top, 38).allowsHitTesting(false)
                }
            }
            .background(drop == .accepted ? stage.color.opacity(0.14) : Color(hex: 0xEEEDE5).opacity(0.75)).clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay { if drop == .accepted { RoundedRectangle(cornerRadius: 14).strokeBorder(stage.color.opacity(0.8), lineWidth: 1.5).allowsHitTesting(false) } }
            .onDrop(of: [.plainText], delegate: BoardColumnDrop(store: store, stage: stage, drop: $drop))
    }
}
enum BoardDrop: Equatable { case accepted, blocked(String) }
// While a card hovers, the column checks it against the menus' rules and shows
// whether it will land; the drop itself goes through the same check.
struct BoardColumnDrop: DropDelegate {
    let store: CampStore
    let stage: Stage
    @Binding var drop: BoardDrop?
    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.plainText]) }
    func dropEntered(info: DropInfo) {
        guard let card = store.draggedCard else { drop = nil; return }
        if let block = store.stageMoveBlock(card, to: stage) { drop = block.reason.map(BoardDrop.blocked) } else { drop = .accepted }
    }
    func dropUpdated(info: DropInfo) -> DropProposal? {
        switch drop {
        case .accepted: return DropProposal(operation: .move)
        case .blocked: return DropProposal(operation: .forbidden)
        case nil: return DropProposal(operation: .cancel)
        }
    }
    func dropExited(info: DropInfo) { drop = nil }
    func performDrop(info: DropInfo) -> Bool {
        drop = nil
        guard let provider = info.itemProviders(for: [.plainText]).first else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { [store, stage] value, _ in
            guard let payload = value as? String else { return }
            Task { @MainActor in store.dropCard(payload, on: stage) }
        }
        return true
    }
}
struct SessionCard: View {
    @ObservedObject var store: CampStore
    let session: CampSession
    var live: LiveState? { store.activityFor(session) }
    var running: Bool { store.isBusy(session) }
    var waiting: Bool { store.conversation(session)?.approvals.isEmpty == false || store.cloudSessions[session.id]?.state == "waiting" || live?.state == "waiting" }
    var statusText: String {
        if store.movingSessions.contains(session.id) { return "Continuing on another account" }
        if waiting { return session.isCloud && store.cloudSessions[session.id]?.ownerUserId != store.cloud.credential?.actor.userId ? "Waiting for the owner" : "Waiting for your approval" }
        guard let live else { return store.executionSession(session)?.executionLocation == "cloud" ? "Running in Cloud" : "Running in Camp" }
        return live.state == "running" ? "Running in \(live.owner)" : live.state == "idle" ? "Open in \(live.owner)" : "\(live.owner) · \(campStateLabel(live.state))"
    }
    // The status row's words; the card's spoken status adds any queue. A card
    // waiting for an account says so instead of only "Needs you".
    var statusLine: String {
        if running || live != nil { return statusText }
        if let reset = store.autoContinue.waiting[session.id] { return store.autoContinue.waitingCardText(reset) }
        return store.stage(session).rawValue
    }
    var spokenStatus: String {
        let queued = store.queued(session).count
        return queued == 0 ? statusLine : "\(statusLine), \(queued) queued"
    }
    var body: some View {
        CampTaskCard(store: store, session: session, spokenStatus: spokenStatus) {
            HStack {
                CampCardProvider(provider: session.provider, label: session.displayProvider).allowsHitTesting(false)
                if session.isCloud && store.cloudSessions[session.id]?.shared == true { Image(systemName: "person.2").font(.system(size: 9)).foregroundStyle(campMuted).help("Shared Camp session") }
                Spacer()
                Menu { SessionCardMenu(store: store, session: session) } label: { CampIconLabel(symbol: "ellipsis").foregroundStyle(campMuted) }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("More actions").accessibilityLabel("Actions for \(session.title)")
            }
        } models: {
            ModelMenu(store: store, session: session).frame(maxWidth: .infinity, alignment: .leading)
        } status: {
            HStack(alignment: .center, spacing: 6) {
                if running || live != nil {
                    HStack(spacing: 7) {
                        if waiting { Image(systemName: "hand.raised").frame(width: 12, height: 12) }
                        else if running { ProgressView().controlSize(.mini).frame(width: 12, height: 12) }
                        else { Circle().fill(campGreen).frame(width: 5, height: 5) }
                        Text(statusLine).lineLimit(1)
                    }.foregroundStyle(campGreen).font(.system(size: 10))
                } else {
                    Image(systemName: store.stage(session) == .done ? "checkmark" : "circle").font(.system(size: 7))
                    Text(statusLine)
                }
                Spacer(minLength: 0)
                if !store.queued(session).isEmpty { Text("\(store.queued(session).count) queued").font(.system(size: 10)).foregroundStyle(campMuted) }
            }
        } actions: {
            HStack(spacing: 6) {
                let subagents = store.subagentCount(session)
                if subagents > 0 {
                    CampPlainButton { store.openSubagents(session) } label: {
                        Label(subagents == 1 ? "1 subagent" : "\(subagents) subagents", systemImage: "person.2").lineLimit(1).fixedSize()
                            .frame(minHeight: 28).contentShape(Rectangle())
                    }.help("Show this session’s subagents")
                }
                Spacer(minLength: 4)
                ExecutionLocationButton(store:store,session:session)
                // The card itself is the Open button for VoiceOver.
                CampCardOpenAction(title: "Open chat") { store.open(session) }.accessibilityHidden(true)
            }
        }
            .contextMenu { SessionCardMenu(store: store, session: session) }
    }
}

// What a session card's ··· menu and right-click menu offer, in order. Both
// menus render this one list, so they can't drift apart.
enum SessionCardAction: Hashable { case open, subagents, stages, project, saveToCamp, permissions, share }
extension CampStore {
    func sessionCardActions(_ s: CampSession) -> [SessionCardAction] {
        var actions: [SessionCardAction] = subagentCount(s) > 0 ? [.open, .subagents] : [.open]
        actions += [.stages, .project]
        if planning.ticket(s.id) != nil { actions.append(.saveToCamp) }
        if !s.isCloud && !s.isSharedPlan && s.provider != "Planning" { actions.append(.permissions) }
        if shareSource(s) != nil { actions.append(.share) }
        return actions
    }
}
struct SessionCardMenu: View {
    @ObservedObject var store: CampStore
    let session: CampSession
    var body: some View {
        ForEach(store.sessionCardActions(session), id: \.self) { action in
            switch action {
            case .open: Button("Open chat") { store.open(session) }
            case .subagents: Button("Show subagents") { store.openSubagents(session) }
            case .stages: Divider(); StageMoveItems(store: store, session: session); Divider()
            case .project: ProjectAssignmentMenu(store: store, session: session)
            case .saveToCamp: Button("Save to Camp", systemImage: "icloud.and.arrow.up") { store.planPromotionSheet = session }
            case .permissions: Button("Permissions…") { store.permissionSheet = session }
            case .share: if let local = store.shareSource(session) { Divider(); Button("Share with Camp…") { store.shareSheet = local } }
            }
        }
    }
}

// Stage choices for a session's menus: Ready and Done, the current one checked,
// and no moves while a turn runs. Board columns take dropped cards on the same rules.
struct StageMoveItems: View {
    @ObservedObject var store: CampStore
    let session: CampSession
    var prefix = "Move to "
    // The stages the menu offers, each enabled only when a drop there would move the card.
    static func options(_ store: CampStore, _ session: CampSession) -> [(stage: Stage, enabled: Bool)] {
        let current = store.stage(session), choosable = store.canChooseStage(session), locked = !store.canMoveStage(session)
        return Stage.manual.map { ($0, StageMoveBlock.check(from: current, to: $0, choosable: choosable, locked: locked) == nil) }
    }
    var body: some View {
        let current = store.stage(session)
        ForEach(Self.options(store, session), id: \.stage) { option in
            Button { store.move(session.id, option.stage) } label: {
                if option.stage == current { Label(prefix + option.stage.rawValue, systemImage: "checkmark") } else { Text(prefix + option.stage.rawValue) }
            }.disabled(!option.enabled)
        }
        if !store.canMoveStage(session) { Text(StageMoveBlock.running.reason ?? "") }
        else if !Stage.manual.contains(current) { Text("Now in \(current.rawValue)") }
    }
}

struct RecentSessionsList: View {
    @ObservedObject var store: CampStore
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Recent sessions").font(.system(size: 11)).foregroundStyle(campMuted)
                    Spacer()
                    Text("\(store.recentSessions.count)").font(.system(size: 10)).foregroundStyle(campMuted)
                }.padding(.horizontal, 16).padding(.top, 10)
                CampDropdown(title: store.recentType, accessibilityLabel: "Filter recent sessions", icon: "line.3.horizontal.decrease",
                    entries: ["All types", "Planning", "Codex", "Claude"].map { value in
                        CampMenuEntry(title: value, checked: store.recentType == value, action: { store.setRecentType(value) })
                    }).padding(.horizontal, 14)
                ScrollView {
                LazyVStack(spacing: 5) {
                    ForEach(store.recentSessions) { s in CampPlainButton { store.open(s) } label: {
                        HStack(alignment: .top, spacing: 8) {
                            ProviderMark(provider: s.provider, size: 15).frame(width: 25, height: 25)
                                .background(ProviderMark.wash(s.provider)).clipShape(RoundedRectangle(cornerRadius: 6)).padding(.top, 1)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(s.title).font(.system(size: 12, weight: .medium)).lineLimit(2)
                                Text("\(Text(s.displayProvider).foregroundColor(ProviderMark.ink(s.provider)))\(Text(" · \(store.projectSummary(s))").foregroundColor(campMuted))")
                                    .font(.system(size: 10)).lineLimit(1)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 7).padding(.vertical, 8)
                            .background(store.selectedID == s.id ? Color(hex: 0xEEEEE7) : .clear).clipShape(RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                    } }
                    if store.recentSessions.isEmpty { Text("No recent \(store.recentType == "All types" ? "" : store.recentType.lowercased() + " ")sessions").font(.caption).foregroundStyle(campMuted).padding() }
                }.padding(10)
                }
                Text("Type @ to attach a session").font(.system(size: 10)).foregroundStyle(campMuted)
                    .padding(.horizontal, 16).padding(.bottom, 12)
        }
    }
}
struct ChatView: View {
    @ObservedObject var store: CampStore
    private var pickedChild: ChildSession? {
        get { store.selectedChild }
        nonmutating set { store.selectedChildID = newValue?.id }
    }
    @State private var subagentsExpanded = true
    @FocusState private var subagentsFocused: Bool
    @State private var contextPicking = false
    @State private var contextQuery = ""
    // Follow new messages only while the reader is at the end of the chat.
    @State private var followLatest = true
    // The first message shown before "Load earlier messages", kept in view.
    @State private var earlierAnchor: String?
    var currentChild: ChildSession? { store.children.first { $0.id == pickedChild?.id } }
    var body: some View {
        GeometryReader { bounds in
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                if let session = store.selected {
                    VStack(alignment: .leading, spacing: 9) {
                        ProviderBadge(provider: session.provider, label: session.displayProvider)
                        Text(session.title).font(.system(size: 12, weight: .medium)).lineLimit(2)
                    }.padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 4)
                    CampPlainButton { pickedChild = nil } label: {
                        HStack(spacing: 9) {
                            ProviderMark(provider: session.provider, size: 15)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(session.isPlan ? "Implementation" : "Main chat").font(.system(size: 12, weight: .medium))
                                Text("\(session.displayProvider) · \(store.projectSummary(session))").font(.system(size: 10)).foregroundStyle(campMuted).lineLimit(1)
                            }
                            Spacer(minLength: 0)
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
                            .background(pickedChild == nil ? Color(hex: 0xDFE5D8) : .clear).clipShape(RoundedRectangle(cornerRadius: 7))
                            .contentShape(Rectangle())
                    }.padding(.horizontal, 10).accessibilityLabel(session.isPlan ? "Implementation" : "Main chat")
                    CampPlainButton { subagentsExpanded.toggle() } label: {
                        HStack(spacing: 6) {
                            Image(systemName: subagentsExpanded ? "chevron.down" : "chevron.right").font(.system(size: 8))
                            Text("Subagents"); Spacer()
                            if store.childrenLoading { ProgressView().controlSize(.mini) }
                            Text("\(store.children.count)")
                        }.font(.system(size: 10)).foregroundStyle(campMuted).frame(height: 26).contentShape(Rectangle())
                    }.padding(.horizontal, 16).accessibilityLabel("Subagents, \(store.children.count)")
                        .accessibilityValue(subagentsExpanded ? "Expanded" : "Collapsed").focused($subagentsFocused)
                    if subagentsExpanded {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 5) {
                            ForEach(store.children) { child in
                                CampPlainButton { pickedChild = child } label: {
                                    HStack(alignment: .top, spacing: 8) {
                                        if child.status == "running" || child.status == "syncing" { ProgressView().controlSize(.mini).frame(width: 13, height: 13) }
                                        else { ProviderMark(provider: session.provider, size: 13) }
                                        VStack(alignment: .leading, spacing: 4) {
                                            Text(child.name).font(.system(size: 11, weight: .medium)).lineLimit(1)
                                            Text(child.phase.isEmpty ? child.workflow : child.phase).font(.system(size: 10)).foregroundStyle(campMuted).lineLimit(1)
                                        }
                                        Spacer(minLength: 0)
                                        Text(campStateLabel(child.status)).font(.system(size: 10)).foregroundStyle(campMuted).lineLimit(1)
                                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 5).padding(.vertical, 8)
                                        .background(pickedChild?.id == child.id ? Color(hex: 0xDFE5D8) : .clear).clipShape(RoundedRectangle(cornerRadius: 7))
                                        .contentShape(Rectangle())
                                }.disabled(child.status=="syncing")
                            }
                            if store.children.isEmpty && !store.childrenLoading {
                                Text("No saved subagents").font(.system(size: 10)).foregroundStyle(campMuted).padding(10)
                            }
                        }.padding(.leading, 7)
                    }.overlay(alignment: .leading) { Rectangle().fill(Color(hex: 0xCCD4C5)).frame(width: 1) }
                        .padding(.leading, 23).padding(.trailing, 10)
                        .frame(maxHeight: store.children.isEmpty ? 35 : min(CGFloat(store.children.count) * 54, 180))
                    }
                    if session.isPlan {
                        CampPlainButton { store.reviewingPlan = session.id } label: {
                            Label("Planning history", systemImage: "clock.arrow.circlepath").font(.system(size: 11)).foregroundStyle(campMuted)
                                .frame(maxWidth: .infinity, alignment: .leading).frame(height: 28).contentShape(Rectangle())
                        }.padding(.horizontal, 16)
                    }
                    Divider().padding(.horizontal, 14).padding(.top, 6)
                }
                RecentSessionsList(store: store)
            }.frame(width: 230)
            Rectangle().fill(campInk.opacity(0.08)).frame(width: 1)
            VStack(spacing: 0) {
                if let child = currentChild, let parent = store.selected {
                    ChildTranscriptView(store: store, parent: store.shareSource(parent) ?? parent, child: child, openMain: { pickedChild = nil }).id("\(parent.id):\(child.id)")
                } else if let s = store.selected {
                    chatHeader(s).padding(.horizontal, 22).padding(.vertical, 8)
                    if store.planning.ticket(s.id)?.implementation != nil { ImplementationStatusView(store: store, planning: store.planning, id: s.id) }
                    if let live = store.activityFor(s) { Text("\(live.owner) · \(campStateLabel(live.state)) · Model choice applies to the next Camp reply").font(.system(size: 11)).foregroundStyle(campGreen).padding(.bottom, 8) }
                    HStack { Text(s.sourceLabel).font(.system(size: 10, weight: .medium)); if !s.accountID.isEmpty { Text("· author \(s.accountID.prefix(8))").font(.system(size: 10)).foregroundStyle(campMuted) }; ExecutionLocationButton(store:store,session:s); Spacer(); Menu(store.stage(s).rawValue) { StageMoveItems(store: store, session: s, prefix: "") }.fixedSize().help("Board column").accessibilityLabel("Board column, \(store.stage(s).rawValue)") }.padding(.horizontal, 22).padding(.vertical, 10)
                    SessionContextChips(store: store, mentions: store.mentions, destination: s, transcriptStrip: true)
                      ScrollViewReader { proxy in
                        CampTranscriptViewport(padding: 25, pinned: $followLatest, followBottom: { proxy.scrollTo("bottom", anchor: .bottom) }) {
                            // Pages are bounded to 120 messages; measure their real heights so
                            // scrolling to the end cannot land in a lazy stack's estimated gap.
                            VStack(alignment: .leading, spacing: 22) {
                                if s.isCloud ? store.remoteHasMore : store.historyTotal > store.messages.count {
                                    Button("Load earlier messages") { earlierAnchor = store.messages.first?.id; followLatest = false; store.loadHistory(more: true) }.font(.caption)
                                }
                                if store.loading { ProgressView().controlSize(.small) }
                                let dividers = store.moveDividers(s)
                                ForEach(store.messages) { m in
                                    if let text = dividers.anchored[m.id] { SessionMoveDivider(text: text) }
                                    MessageView(message: dividers.campSent.contains(m.id) ? m.sentByCamp : m, provider: s.displayProvider, attachmentAccess: store.attachmentAccess(session: s, message: m)).equatable().id(m.id)
                                }
                                ForEach(dividers.trailing, id: \.self) { SessionMoveDivider(text: $0) }
                                if let run = store.conversation(s) { MessageView(message: run.streamedMessage, provider: s.displayProvider) }
                                if s.isCloud { CloudStreamMessages(live: store.cloud.live, provider: s.provider) }
                                Color.clear.frame(height: 1).id("bottom")
                            }
                        }
                        .onReceive(store.$messages) { new in
                            // Older messages arrived above: stay on the message the reader was at.
                            if let anchor = earlierAnchor, new.first?.id != anchor, new.contains(where: { $0.id == anchor }) {
                                earlierAnchor = nil
                                DispatchQueue.main.async { if store.selectedID == s.id { proxy.scrollTo(anchor, anchor: .top) } }
                                return
                            }
                            let target = store.notificationMessageID.flatMap { id in new.contains(where: { $0.id == id }) ? id : nil }
                            guard target != nil || followLatest else { return }
                            DispatchQueue.main.async { if store.selectedID == s.id { proxy.scrollTo(target ?? "bottom", anchor: .bottom) } }
                        }
                        .onChange(of: store.notificationMessageID) { _, id in if let id, store.messages.contains(where: { $0.id == id }) { proxy.scrollTo(id, anchor: .bottom) } }
                        .onChange(of: store.liveText) { _, _ in
                            guard followLatest else { return }
                            DispatchQueue.main.async { if store.selectedID == s.id { proxy.scrollTo("bottom", anchor: .bottom) } }
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if !followLatest { CampJumpToLatest { followLatest = true; proxy.scrollTo("bottom", anchor: .bottom) } }
                        }
                        .onAppear { proxy.scrollTo("bottom", anchor: .bottom); if s.isCloud { store.loadHistory(silent: true) } }
                        .onDisappear { if s.isCloud { store.cloud.live.stop() } }
                      }
                    VStack(alignment: .leading, spacing: 9) {
                        if let conversation = store.conversation(s) { ConversationApprovalsView(conversation: conversation) }
                        if let remote = store.cloudSessions[s.id] { CloudRequestQueueView(cloud: store.cloud, session: remote); SessionActivityView(cloud: store.cloud, session: remote) }
                        else { PromptQueueView(store: store, session: s) }
                        if let remote = store.cloudSessions[s.id] {
                            CloudControlQueueView(cloud:store.cloud,sessionID:remote.id) { text in store.restoreControlDraft(text,for:s.id) }
                        }
                        if store.chatOnly(s) {
                            HStack(spacing: 8) {
                                Image(systemName: "lock").foregroundStyle(campGreen).accessibilityHidden(true)
                                Text("Chat only · \(s.displayProvider) can't edit files or run commands in this session").font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                                Spacer(minLength: 8)
                                Button("Allow edits…") { store.openPermissions(s, allowingEdits: true) }.controlSize(.small)
                                    .help("Open Permissions with workspace access and approvals when needed")
                            }.padding(.horizontal, 10).padding(.vertical, 6).background(campGreen.opacity(0.08)).clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        TextEditor(text: $store.draft).font(.system(size: 13)).scrollContentBackground(.hidden).frame(minHeight: 64, maxHeight: 84)
                            .accessibilityLabel("Message \(s.displayProvider)").accessibilityHint(composerPrompt(s))
                            .padding(8)
                            .overlay(alignment: .topLeading) {
                                if store.draft.isEmpty {
                                    Text(composerPrompt(s)).font(.system(size: 13)).foregroundStyle(campMuted)
                                        .padding(.horizontal, 13).padding(.vertical, 8).allowsHitTesting(false).accessibilityHidden(true)
                                }
                            }
                            .background(.white).clipShape(RoundedRectangle(cornerRadius: 10)).overlay(RoundedRectangle(cornerRadius: 10).stroke(campInk.opacity(0.13)))
                        HStack(spacing: 10) {
                            Text(store.chatRunning(s) ? "Steer now or queue for after this turn" : s.isCloud ? (store.executionSession(s)?.executionLocation == "cloud" ? "Saved to Camp · Runs in Cloud with the selected account" : "Saved to Camp · Runs on the session owner's Mac after approval") : store.activityFor(s) != nil ? "Open in \(s.provider) · Camp queue waits until it is closed" : store.chatOnly(s) ? store.credentialSummary(s) : "\(store.credentialSummary(s)) · \(store.permissionSettings(s).summary)")
                                .font(.system(size: 11)).foregroundStyle(campMuted).fixedSize(horizontal: false, vertical: true)
                            if let size = chatPromptSize(store.draft) {
                                if store.draft.utf8.count > chatPromptLimit { CampErrorText(size, size: 11) }
                                else { Text(size).font(.system(size: 11)).foregroundStyle(campMuted) }
                            }
                            Spacer(minLength: 8)
                            // Codex can't send Camp's context tools to a model provider yet.
                            if s.backend == nil {
                                Button { contextQuery = ""; contextPicking = true } label: {
                                    Text("@ Context").padding(.horizontal, 6).frame(minHeight: 28).contentShape(Rectangle())
                                }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(campGreen)
                                    .accessibilityLabel("Attach session context")
                                    .popover(isPresented: $contextPicking) { SessionContextPicker(store: store, destination: s, query: contextQuery) { contextPicking = false } }
                            }
                            if store.chatRunning(s) || store.activityFor(s) != nil || store.movingSessions.contains(s.id) {
                                Button("Queue") { store.enqueueDraft() }.disabled(!chatPromptReady(store.draft)).keyboardShortcut(.return, modifiers: [.command, .shift])
                            }
                            if store.chatRunning(s) {
                                Button("Stop", role: .destructive) { store.stop() }
                                Button(store.steering ? "Sending…" : "Steer") { followLatest = true; store.steerDraft() }.buttonStyle(.borderedProminent).tint(campGreen)
                                    .disabled(!store.readyToSteer || store.steering || !chatPromptReady(store.draft)).keyboardShortcut(.return, modifiers: .command)
                                    .help(s.provider == "Codex" ? "Add input to the current turn" : "Interrupt the current response and send the new direction")
                            } else {
                                Button { followLatest = true; store.send() } label: { Label("Send", systemImage: "arrow.up") }.buttonStyle(.borderedProminent).tint(campGreen)
                                    .disabled(!chatPromptReady(store.draft) || store.loading || store.activityFor(s) != nil || store.preparingPrompts.contains(s.id) || store.movingSessions.contains(s.id)).keyboardShortcut(.return, modifiers: .command)
                            }
                        }
                    }.padding(20)
                } else {
                    Spacer(); Mascot(size: 120); Text("Choose a session to continue").foregroundStyle(campMuted)
                    Button("New session") { store.newSession() }.padding(.top, 6)
                    Spacer()
                }
            }.frame(maxWidth: .infinity)
        }
        .frame(width:bounds.size.width,height:bounds.size.height)
        }
        .task(id: store.selectedID) {
            pickedChild = nil
            contextPicking = false
            followLatest = true; earlierAnchor = nil
            if let session=store.selected,session.isCloud {store.loadChildren(session)}
            else if let session = store.selected, let local = store.executionSource(session) { store.loadChildren(local) }
            else { store.children = [] }
        }
        .onChange(of: store.draft) { old, text in
            if !contextPicking, store.selected?.backend == nil, sessionMentionTyped(from: old, to: text) { contextQuery = ""; contextPicking = true }
        }
        .onChange(of: store.children.map(\.id)) { _, ids in
            if let child = pickedChild, !ids.contains(child.id) { pickedChild = nil }
        }
        .onAppear(perform: showRequestedSubagents)
        .onChange(of: store.revealSubagents) { _, reveal in if reveal { showRequestedSubagents() } }
    }
    // A card's Subagents control opens the chat on the subagent list.
    private func showRequestedSubagents() {
        guard store.revealSubagents else { return }
        store.revealSubagents = false; subagentsExpanded = true; subagentsFocused = true
    }
    private func composerPrompt(_ s: CampSession) -> String {
        if store.chatRunning(s) { return "Steer this turn · ⌘↩ to steer, ⇧⌘↩ to queue" }
        if store.activityFor(s) != nil { return "Queue a message for after \(s.provider) closes · ⇧⌘↩ to queue" }
        return s.backend == nil ? "Message \(s.displayProvider) · Type @ to attach a session · ⌘↩ to send" : "Message \(s.displayProvider) · ⌘↩ to send"
    }
    private func chatHeader(_ session: CampSession) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .bottom, spacing: 10) {
                chatHeading(session).fixedSize().frame(height: 30)
                Spacer(minLength: 8)
                ModelMenu(store: store, session: session, expanded: true).frame(width: 396)
                chatActions(session)
            }
            VStack(alignment: .trailing, spacing: 8) {
                HStack { chatHeading(session); Spacer(); chatActions(session) }
                ModelMenu(store: store, session: session, expanded: true).frame(maxWidth: 396)
            }
        }
    }
    private func chatHeading(_ session: CampSession) -> some View {
        HStack(spacing: 7) {
            ProviderMark(provider: session.provider, size: 16)
            Text(session.isPlan ? "Implementation" : "Main chat")
        }.font(.system(size: 11))
    }
    private func chatActions(_ session: CampSession) -> some View {
        HStack(spacing: 4) {
            if let local = store.shareSource(session) {
                Button { store.shareSheet = local } label: { CampIconLabel(symbol: "person.2") }
                    .buttonStyle(.plain).help("Share with Camp").accessibilityLabel("Share with Camp")
            }
            if !session.isCloud && !session.isSharedPlan && session.provider != "Planning" {
                Button { store.permissionSheet = session } label: { CampIconLabel(symbol: "lock.shield") }
                    .buttonStyle(.plain).help("Permissions").accessibilityLabel("Permissions")
            }
        }
    }
}
struct PromptQueueView: View {
    @ObservedObject var store: CampStore
    let session: CampSession
    var items: [QueuedPrompt] { store.queued(session) }
    var body: some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Queued prompts · \(items.count)").font(.system(size: 11, weight: .semibold))
                    Spacer()
                    if store.queuePaused {
                        Button("Resume queue") { store.resumeQueue() }.disabled(store.runningID != nil || store.activityFor(session) != nil || store.movingSessions.contains(session.id))
                    } else {
                        Button("Pause queue") { store.queuePaused = true }
                    }
                }.font(.system(size: 10))
                if let wait = store.accountWait(session) { CampErrorText(wait, size: 11) }
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            HStack(alignment: .top, spacing: 9) {
                                Text("\(index + 1)").foregroundStyle(campMuted)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.text).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                                    if item.byCamp == true { Text("Sent by Camp to continue").foregroundStyle(campMuted) }
                                    if let problem = item.problem { CampErrorText(problem) }
                                    if item.state == "needsReview" { CampErrorText("Unconfirmed · Check the transcript before resubmitting") }
                                    else if item.state == "sending" { Text("Starting…").foregroundStyle(campMuted) }
                                    else if item.state == "moving" { Text("Continuing on another account…").foregroundStyle(campMuted) }
                                }
                                Button { store.editQueued(item) } label: { CampIconLabel(symbol: "pencil") }.help("Edit queued prompt").disabled(CampStore.queueLocked(item))
                                Button { store.removeQueued(item) } label: { CampIconLabel(symbol: "xmark") }.help("Remove queued prompt").disabled(CampStore.queueLocked(item))
                            }.font(.system(size: 11)).buttonStyle(.plain)
                        }
                    }
                // At least one row stays visible when a wait line takes room above it.
                }.frame(minHeight: 44, maxHeight: 110)
            }.padding(12).background(campGreen.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 9))
        }
    }
}
struct ModelMenu: View {
    @ObservedObject var store: CampStore
    let session: CampSession
    var expanded = false
    static func effortName(_ value: String) -> String { ModelSettingsMenu.effortName(value) }
    static func speedName(_ value: String) -> String { ModelSettingsMenu.speedName(value) }
    var body: some View { settings }
    var settings: ModelSettingsMenu {
        ModelSettingsMenu(provider: session.provider, title: session.title, sessionModel: session.model,
            modelLabel: store.modelLabel(session), models: store.availableModels(session), caps: store.capabilities(session),
            choice: store.tuning(session), locked: store.conversation(session) != nil, reported: store.reportedSettings(session),
            sessionSettings: store.sessionSettings(session) ?? ReportedModelSettings(), inheritsModel: store.modelChoices[session.id] == nil,
            expanded: expanded, backend: session.backend,
            selectModel: { store.selectModel(session, $0) }, tune: { store.tune(session, effort: $0, speed: $1) })
    }
}
struct ModelSettingsMenu: View {
    let provider: String
    let title: String
    let sessionModel: String
    let modelLabel: String
    let models: [ModelOption]
    let caps: ModelOption
    let choice: ModelTuning
    let locked: Bool
    var reported: ReportedModelSettings? = nil
    // What the session itself runs with. When set, the card shows it instead of
    // the choice, and an empty choice is named after it.
    var sessionSettings: ReportedModelSettings? = nil
    var inheritsModel = false
    var expanded = false
    var planningRow = false
    var context = "Model for the next Camp reply"
    // A provider profile's catalog has no speed tiers; hide a choice of one.
    var backend: ModelProviderBackend? = nil
    let selectModel: (String) -> Void
    let tune: (String?, String?) -> Void
    var showsSpeed: Bool { backend == nil || caps.speeds.contains { $0 != "standard" } }
    // Nor do its models without reasoning levels have an effort to choose.
    var showsEffort: Bool { backend == nil || !caps.efforts.isEmpty }
    // The card names what the session runs with, or what a saved request or
    // planner chose; Camp's next-reply choice never reaches a session's card.
    var cardText: String {
        let shown = sessionSettings ?? reported ?? ReportedModelSettings(effort: choice.effort, speed: choice.speed)
        return Self.settingsText(effort: showsEffort ? shown.effort ?? "" : "", speed: showsSpeed ? shown.speed ?? "" : "", ultracode: shown.ultracode == true)
    }
    // Unknown and unchosen values are left out, and so is Standard speed.
    static func settingsText(effort: String, speed: String, ultracode: Bool = false) -> String {
        var parts = ultracode ? ["Ultracode"] : []
        if !effort.isEmpty { parts.append(effortText(effort)) }
        if speed == "fast" || speed == "ultrafast" { parts.append(speedName(speed)) }
        return parts.joined(separator: " · ")
    }
    // A metadata line such as "Codex · sol · High effort", skipping empty parts.
    static func settingsLine(_ names: [String], effort: String, speed: String) -> String {
        (names + [settingsText(effort: effort, speed: speed)]).filter { !$0.isEmpty }.joined(separator: " · ")
    }
    // An empty choice follows the session: its own value when known.
    private var inheritedEffort: String? {
        guard let effort = sessionSettings?.effort, !effort.isEmpty else { return nil }
        return (sessionSettings?.ultracode == true ? "Ultracode · " : "") + Self.effortName(effort)
    }
    // Short enough for the narrow Effort and Speed fields: "Session · High".
    private func inheritedTitle(_ value: String?) -> String {
        guard sessionSettings != nil else { return "Default" }
        return value.map { "Session · \($0)" } ?? "Session"
    }
    private func inheritedEntry(_ value: String?) -> String {
        guard sessionSettings != nil else { return "Default" }
        return value.map { "Same as session · \($0)" } ?? "Same as session"
    }
    var effortTitle: String {
        if let reported { return reported.effort.map(Self.effortName) ?? "Not reported" }
        return choice.effort.isEmpty ? inheritedTitle(inheritedEffort) : Self.effortName(choice.effort)
    }
    private var inheritedSpeed: String? { sessionSettings?.speed.flatMap { $0.isEmpty ? nil : Self.speedName($0) } }
    var speedTitle: String {
        if let reported { return reported.speed.map(Self.speedName) ?? "Speed not reported" }
        return choice.speed.isEmpty ? inheritedTitle(inheritedSpeed) : Self.speedName(choice.speed)
    }
    // A provider profile's catalog names its models; show that name, not the ID.
    private func modelName(_ id: String) -> String { backend == nil ? id : models.first { $0.id == id }?.label ?? id }
    var displayedModel: String {
        guard reported == nil else { return reported?.model ?? Self.unknownModel }
        guard inheritsModel, let sessionSettings else { return modelName(modelLabel) }
        return inheritedTitle(sessionSettings.model.map(modelName))
    }
    var cardModel: String {
        guard let sessionSettings else { return displayedModel }
        return sessionSettings.model.map(modelName) ?? Self.unknownModel
    }
    static let unknownModel = "Model not recorded"
    static func effortName(_ value: String) -> String {
        switch value { case "": return "Default"; case "xhigh": return "Extra high"; default: return value.capitalized }
    }
    // A card or reply line: "High effort", or "No reasoning" for a model's none level.
    static func effortText(_ value: String) -> String { value == "none" ? "No reasoning" : effortName(value) + " effort" }
    static func speedName(_ value: String) -> String { value == "ultrafast" ? "Ultra Fast" : value.capitalized }
    var body: some View {
        if expanded {
            ViewThatFits(in: .horizontal) {
                GeometryReader { geometry in
                    let columns = CGFloat((showsEffort ? 1 : 0) + (showsSpeed ? 1 : 0))
                    let unit = max(0, geometry.size.width - 8 * columns) / (1.6 + columns)
                    HStack(alignment: .top, spacing: 8) {
                        modelField.frame(width: unit * 1.6)
                        if showsEffort { effortField.frame(width: unit) }
                        if showsSpeed { speedField.frame(width: unit) }
                    }
                }.frame(minWidth: 396).frame(height: 46)
                VStack(alignment: .leading, spacing: 8) {
                    modelField
                    HStack(alignment: .top, spacing: 8) { if showsEffort { effortField }; if showsSpeed { speedField } }
                }.frame(minWidth: 220)
            }
        } else { compact }
    }
    private var compact: some View {
        VStack(alignment: .leading, spacing: 3) {
            if locked {
                modelLabelView.accessibilityElement(children: .ignore)
                    .accessibilityLabel("Model settings for \(title)")
                    .accessibilityValue(([cardModel, cardText].filter { !$0.isEmpty }).joined(separator: ", ") + ", current run")
            } else { settingsMenu }
            // A plain line: on a board card a click on it opens the card.
            if !planningRow && !cardText.isEmpty {
                Text(cardText)
                    .font(.system(size: 10)).foregroundStyle(campMuted).lineLimit(1).allowsHitTesting(false)
            }
        }.help(([backend?.name ?? provider, cardModel, cardText]).filter { !$0.isEmpty }.joined(separator: " · "))
    }
    var settingsMenu: some View {
        Menu {
            Text(context)
            modelOptions
            Divider()
            if showsEffort {
                Menu("Effort · \(choice.effort.isEmpty ? inheritedTitle(inheritedEffort) : Self.effortName(choice.effort))") {
                    effortOptions
                }
            }
            if showsSpeed {
                Menu("Speed · \(choice.speed.isEmpty ? inheritedTitle(inheritedSpeed) : Self.speedName(choice.speed))") {
                    speedOptions
                }
            }
        } label: {
            modelLabelView
        }
        .menuStyle(.borderlessButton).fixedSize(horizontal: false, vertical: true)
        .disabled(locked).accessibilityLabel("Model settings for \(title)")
        .accessibilityValue(([cardModel, cardText].filter { !$0.isEmpty }).joined(separator: ", "))
    }
    private var modelEntries: [CampMenuEntry] {
        var result = [sessionSettings == nil ? CampMenuEntry(title: "Use session model", action: { selectModel("") })
            : CampMenuEntry(title: inheritedEntry(sessionSettings?.model.map(modelName)), checked: inheritsModel, action: { selectModel("") })]
        if !sessionModel.isEmpty && !models.contains(where: { $0.id == sessionModel && ($0.showInPicker || provider == "Claude") }) {
            result.append(CampMenuEntry(title: sessionModel, action: { selectModel(sessionModel) }))
        }
        if provider == "Claude" {
            result.append(CampMenuEntry(title: "Latest aliases"))
            result += models.filter { !$0.id.hasPrefix("claude-") && $0.showInPicker }.map(modelEntry)
            result.append(CampMenuEntry(title: "Model versions"))
            result += models.filter { $0.id.hasPrefix("claude-") }.map(modelEntry)
        } else {
            result.append(CampMenuEntry(title: "Model versions"))
            result += models.filter(\.showInPicker).map(modelEntry)
        }
        return result
    }
    private func modelEntry(_ option: ModelOption) -> CampMenuEntry {
        CampMenuEntry(title: option.label, checked: !inheritsModel && option.id == modelLabel, action: { selectModel(option.id) })
    }
    var effortEntries: [CampMenuEntry] {
        var result = [CampMenuEntry(title: "More reasoning can take longer and use more tokens"),
            CampMenuEntry(title: inheritedEntry(inheritedEffort), checked: choice.effort.isEmpty, action: { tune("", nil) })]
        result += caps.efforts.map { level in
            CampMenuEntry(title: Self.effortName(level), checked: choice.effort == level, action: { tune(level, nil) })
        }
        if caps.efforts.isEmpty { result.append(CampMenuEntry(title: "Effort is not advertised for this model")) }
        // Camp's chat replies run without tools, so Ultracode has nothing to orchestrate.
        if sessionSettings?.ultracode == true { result.append(CampMenuEntry(title: "Camp replies run without Ultracode")) }
        return result
    }
    var speedEntries: [CampMenuEntry] {
        var result = [CampMenuEntry(title: "Faster modes can use more allowance or credits"),
            CampMenuEntry(title: inheritedEntry(inheritedSpeed), checked: choice.speed.isEmpty, action: { tune(nil, "") })]
        result += caps.speeds.map { speed in
            CampMenuEntry(title: Self.speedName(speed), checked: choice.speed == speed, action: { tune(nil, speed) })
        }
        if provider == "Claude" && !caps.speeds.contains("fast") { result.append(CampMenuEntry(title: "Fast requires a supported Opus model")) }
        return result
    }
    private var modelOptions: some View { CampMenuEntries(entries: modelEntries) }
    private var effortOptions: some View { CampMenuEntries(entries: effortEntries) }
    private var speedOptions: some View { CampMenuEntries(entries: speedEntries) }
    private var modelField: some View {
        field("Model") {
            CampDropdown(title: displayedModel, accessibilityLabel: "Model settings for \(title)", entries: modelEntries)
        }
    }
    private var effortField: some View {
        field("Effort") {
            CampDropdown(title: effortTitle, accessibilityLabel: "Effort for \(title)", entries: effortEntries)
        }
    }
    private var speedField: some View {
        field("Speed") {
            CampDropdown(title: speedTitle, accessibilityLabel: "Speed for \(title)", entries: speedEntries)
        }
    }
    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        CampSettingsField(label, locked: locked) { content() }
    }
    private var modelLabelView: some View {
        HStack(spacing: 5) {
            if !planningRow { ProviderMark(provider: provider, size: 13, muted: true) }
            Text(cardModel).font(.system(size: 10)).foregroundStyle(cardModel == Self.unknownModel ? campMuted : campInk).lineLimit(1)
        }.frame(minHeight: 24)
    }
}
// Equatable so a streaming flush redraws only rows whose content changed;
// each row's attachment closure is new on every pass, so compare its identity.
struct MessageView: View, Equatable {
    let message: Message
    var metadata: String? = nil
    var provider: String? = nil
    var fontSize: CGFloat = 13
    var attachmentAccess: AttachmentAccess? = nil
    nonisolated static func == (a: MessageView, b: MessageView) -> Bool {
        a.message == b.message && a.metadata == b.metadata && a.provider == b.provider && a.fontSize == b.fontSize && a.attachmentAccess?.id == b.attachmentAccess?.id
    }
    private var responseMetadata: String? {
        guard message.role == "assistant" else { return nil }
        if let metadata { return metadata }
        let parts = [provider, message.settingsDescription].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: message.role == "user" ? "person.crop.circle" : "sparkle")
                Text("\(Text(message.role == "user" ? message.author ?? "You" : "Assistant").fontWeight(.semibold))\(Text(responseMetadata.map { " · " + $0 } ?? "").font(.system(size: 10)).foregroundColor(campMuted))")
            }.font(.system(size: 11)).foregroundStyle(message.role == "user" ? campMuted : campGreen)
            Text((try? AttributedString(markdown: message.text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(message.text)).font(.system(size: fontSize)).lineSpacing(4).textSelection(.enabled)
                .lineLimit(nil).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            if let attachments = message.attachments, !attachments.isEmpty {
                TranscriptAttachmentList(attachments: attachments, access: attachmentAccess)
                    .id(attachmentAccess?.id ?? "unavailable")
            }
        }.padding(message.role == "user" ? 15 : 0).background(message.role == "user" ? Color.white.opacity(0.7) : .clear).clipShape(RoundedRectangle(cornerRadius: 10))
    }
}
struct SourcesView: View {
    @ObservedObject var store: CampStore
    private var location: String { store.sourceTab }
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack { Mascot(); VStack(alignment: .leading, spacing: 4) { Text("Bring your sessions to camp").font(.title2); Text(location == "Local" ? "Local folders only · Credentials stay with each CLI" : location == "Accounts" ? "Keep long work going when an account hits its limit" : location == "Models" ? "Codex with other model providers · Keys stay in this Mac's Keychain" : location == "GitHub" ? "Your GitHub account and repository access" : location == "Defaults" ? "Where new plans run" : "Separate provider sign-ins on your Camp server").foregroundStyle(campMuted).font(.caption) } }
            CampSegmentedControl(options: [("Local", "Local profiles"), ("Accounts", "Usage limits"), ("Models", "Model providers"), ("Cloud", "Cloud accounts"), ("GitHub", "GitHub"), ("Defaults", "Defaults")], selection: $store.sourceTab).accessibilityLabel("Source location")
            ScrollView {
                if location == "Local" {
                    VStack(alignment: .leading, spacing: 14) {
                        LocalProfileList(sources: store.sources)
                        Text("Add another account’s CODEX_HOME or CLAUDE_CONFIG_DIR folder. Cloud-only chats and unreadable macOS user folders are not imported. A saved chat’s author may differ from the account currently logged into that profile.").font(.system(size: 12)).foregroundStyle(campMuted)
                        if !store.sourceError.isEmpty { CampErrorText(store.sourceError, size: 12) }
                    }
                } else if location == "Accounts" { AutoContinueAccountsView(store: store) }
                else if location == "Models" { ModelProvidersView(store: store) }
                else if location == "Defaults" { ExecutionDefaultsEditor(store: store) }
                else if location == "Cloud" { CampProviderAccountsView(cloud: store.cloud) }
                else { CampGitConnectionsView(cloud: store.cloud) }
            }.frame(maxHeight: .infinity)
            HStack {
                if location == "Local" { Button("Add profile folder") { store.addSource() } }
                if location == "Models" { AddModelProviderButton(providers: store.modelProviders) }
                // Escape closes; Return stays with the Models forms and headers editor.
                Spacer(); Button("Done") { store.sourceSheet = false }.keyboardShortcut(.cancelAction)
            }
        }.padding(28).frame(width: 780, height: 720).background(campCream).foregroundStyle(campInk).tint(campGreen)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor static var reopen: (() -> Void)?
    @MainActor static var prepareToQuit: (() async -> Void)?
    private var quitting = false
    @MainActor static func traceShutdown(_ stage: String) {
        #if CAMP_DEVELOPMENT
        if ProcessInfo.processInfo.environment["CAMP_DEV_SHUTDOWN_TRACE"] == "1" {
            try? FileHandle.standardError.write(contentsOf: Data("Camp shutdown: \(stage)\n".utf8))
        }
        #endif
    }
    func applicationWillFinishLaunching(_ notification: Notification) {
        MacNoticeDelivery.shared.install()
        Self.traceShutdown("installed")
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { if !flag { Self.reopen?() }; return true }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Self.traceShutdown("termination requested")
        guard !quitting else { return .terminateLater }
        guard let prepare = Self.prepareToQuit else { return .terminateNow }
        quitting = true
        Task {
            await prepare()
            Self.traceShutdown("prepared")
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
    func applicationWillTerminate(_ notification: Notification) {
        Self.traceShutdown("terminated")
        for process in Bridge.activeProcesses.values where process.isRunning { process.terminate() }
    }
}
#if !CAMP_TESTING
@main struct CapybaraCampApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var store = CampStore()
    var body: some Scene {
        Window("Capybara Camp", id: "camp") { RootView(store: store).preferredColorScheme(.light) }
            .windowStyle(.hiddenTitleBar).defaultSize(width: 1370, height: 860)
            .commands {
                CommandGroup(after: .appSettings) {
                    Button("Set up Capybara Camp…") { AppDelegate.reopen?(); store.onboarding.open() }
                }
            }
    }
}
#endif
