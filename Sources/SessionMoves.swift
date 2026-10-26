import SwiftUI

// A Camp chat turn that can continue on another account: what to send there
// and the attempt id it went out with.
struct AccountTurn {
    var prompt: String
    var model: String
    var tuning: ModelTuning
    var attemptID: String
    var queueID: String?
    var references: [SessionReference]
    var permissionRevision: String?
}

// Whether the provider may already hold the prompt: never for a turn Camp
// hasn't sent, and for an accepted one with or without output after it.
enum AccountTurnState: Equatable { case unsent, sent(accepted: Bool, output: Bool) }

// Where the chat draws a move's divider: before the message Camp sent on the
// new account, or after the history while that message is still to come.
struct SessionMoveDividers: Equatable {
    var anchored: [String: String] = [:]
    var trailing: [String] = []
}

extension CampStore {
    static let answerPrompt = "Answer my last message"
    static let continuePrompt = "Continue where you stopped"

    // Camp's own local chat turns on a subscription profile take part. Plans,
    // model provider profiles, shared sessions and teammates' requests keep
    // their own rules.
    func continuesOnOtherAccounts(_ s: CampSession) -> Bool {
        autoContinue.enabled && !s.isCloud && !s.isPlan && s.backend == nil && ["Codex", "Claude"].contains(s.provider) &&
            autoContinue.included(s.sourceID) && planning.ticket(s.id) == nil &&
            !sharing.shares.contains(where: { $0.local.id == s.id }) && sources.contains(where: { $0.id == s.sourceID && $0.backend == nil })
    }
    // A profile that can't start another Camp turn right now.
    func profileBusy(_ source: CampSource) -> Bool {
        conversations.count + planning.activeCount + cloud.worker.activePlanningCount >= 4 || planning.uses(source.provider) ||
            cloud.worker.usesPlanningProvider(source.provider) || conversations.values.contains { $0.session.provider == source.provider && $0.session.root == source.root }
    }
    // Codex refuses another account's encrypted reasoning, Claude its
    // thinking signatures.
    static func refusedEncryptedHistory(_ message: String) -> Bool {
        let text = message.lowercased()
        return text.contains("encrypted content") || text.contains("encrypted_content") || text.contains("invalid_encrypted") ||
            text.contains("signature") && text.contains("thinking")
    }
    func accountWait(_ s: CampSession) -> String? {
        guard let reset = autoContinue.waiting[s.id] else { return nil }
        return autoContinue.waitingText(s.provider, reset: reset)
    }

    // Keeps the turn as the session's first queued prompt while Camp finds an
    // account for it.
    func holdTurn(_ s: CampSession, _ turn: AccountTurn) -> String? {
        if let id = turn.queueID, let index = queuedPrompts.firstIndex(where: { $0.id == id }) {
            queuedPrompts[index].state = "moving"; queuedPrompts[index].attemptID = turn.attemptID
            return saveQueue() ? id : nil
        }
        let item = QueuedPrompt(id: UUID().uuidString, sessionID: s.id, text: turn.prompt, model: turn.model, effort: turn.tuning.effort, speed: turn.tuning.speed,
            state: "moving", sources: turn.references.isEmpty ? nil : turn.references, permissionRevision: turn.permissionRevision, attemptID: turn.attemptID)
        queuedPrompts.insert(item, at: queuedPrompts.firstIndex { $0.sessionID == s.id } ?? queuedPrompts.endIndex)
        guard saveQueue() else { queuedPrompts.removeAll { $0.id == item.id }; return nil }
        return item.id
    }
    // The prompt to send after a move: the original again with its attempt id
    // when the provider never recorded it, otherwise a short continuation.
    static func continuation(of item: QueuedPrompt, recorded: Bool, output: Bool) -> QueuedPrompt {
        guard recorded else { var item = item; item.state = "waiting"; return item }
        return QueuedPrompt(id: UUID().uuidString, sessionID: item.sessionID, text: output ? continuePrompt : answerPrompt, model: item.model, effort: item.effort, speed: item.speed,
            sources: item.sources, permissionRevision: item.permissionRevision, attemptID: UUID().uuidString.lowercased())
    }

    // The session's profile is blocked before Camp sends: move first.
    func continueBeforeSending(_ s: CampSession, block: AccountBlock, turn: AccountTurn) -> Bool {
        guard let queueID = holdTurn(s, turn) else { return false }
        movingSessions.insert(s.id)
        Task { await continueElsewhere(s, block: block, queueID: queueID, state: .unsent) }
        return true
    }
    // A turn that hit its account's limit, or the first turn on a new account
    // that refused the moved encrypted history. Returns false for every other
    // result, which then takes the usual path.
    func continueAfterTurn(_ s: CampSession, run: LocalConversation, result: ConversationResult, turn: AccountTurn) -> Bool {
        let refused = result.state == "failed" && result.limit == nil && Self.refusedEncryptedHistory(result.message)
        let move = refused ? autoContinue.moves.last { $0.to == s.id && $0.phase == "committed" && $0.continuationID == turn.attemptID && !$0.stripped } : nil
        guard result.limit != nil || move != nil, continuesOnOtherAccounts(s), let queueID = holdTurn(s, turn) else { return false }
        if let restored = run.takePendingSteer() { restoreControlDraft(restored, for: s.id) }
        if selected.map({ conversation($0)?.id == run.id }) == true {
            messages = run.messages
            // The stripped copy drops the refused attempt, and the retry sends it again.
            if move != nil, let index = messages.firstIndex(where: { $0.id == turn.attemptID }) { messages.removeSubrange(index...) }
            if banner == result.message { banner = "" }
        }
        let output = run.messages.drop { $0.id != turn.attemptID }.dropFirst().contains { $0.role == "assistant" }
        movingSessions.insert(s.id)
        conversations.removeValue(forKey: s.id)
        sharing.localChanged(); cloud.worker.scan(); planning.drain()
        Task {
            if let move { await retryWithoutEncryptedHistory(move, session: s, queueID: queueID) }
            else if let limit = result.limit {
                await continueElsewhere(s, block: AccountBlock(kind: limit.kind, resetsAt: limit.resetsAt), queueID: queueID, state: .sent(accepted: result.accepted, output: output))
            }
        }
        resumeParkedQueues()
        return true
    }

    func continueElsewhere(_ s: CampSession, block: AccountBlock, queueID: String, state: AccountTurnState) async {
        if autoContinue.stale { await autoContinue.refresh(sources) }
        guard let current = sessions.first(where: { $0.id == s.id }), let source = sources.first(where: { $0.id == s.sourceID }),
              let target = autoContinue.target(from: source, sources: sources, busy: profileBusy) else {
            waitForAccount(s, queueID: queueID, state: state); return
        }
        await moveSession(current, to: target, block: block, queueID: queueID, state: state)
    }

    func moveRequest(_ move: SessionMove, strip: Bool) -> SessionMoveRequest {
        SessionMoveRequest(moveID: move.id, attemptID: move.attemptID, from: .init(provider: move.provider, root: move.fromRoot, sessionID: move.sessionID),
                           to: .init(root: move.toRoot), stripEncrypted: strip)
    }
    func sessionMove(_ request: SessionMoveRequest) async throws -> SessionMoveReceipt {
        if let sessionMover { return try await sessionMover(request) }
        return try JSONDecoder().decode(SessionMoveReceipt.self, from: await Bridge.call("session-move", input: JSONEncoder().encode(request)))
    }
    // The session as the destination profile will see it, before its feed
    // lists the copy.
    func movedSession(_ s: CampSession, _ move: SessionMove, path: String = "") -> CampSession {
        var moved = CampSession(id: move.to, sessionID: s.sessionID, provider: s.provider, sourceID: move.toSourceID, sourceLabel: move.toLabel, root: move.toRoot,
                                title: s.title, cwd: s.cwd, updated: max(s.updated, move.created), path: path, accountID: s.accountID, archived: false, model: s.model)
        moved.effort = s.effort; moved.speed = s.speed; moved.ultracode = s.ultracode
        return moved
    }
    // Permissions follow the session with their revision, approved again for
    // the new profile and folder.
    func movedGrant(_ s: CampSession, _ move: SessionMove) async throws -> SessionPermissionGrant? {
        guard let current = sessionPermissions.grants[s.id] else { return nil }
        let context = try await inspectExecution(movedSession(s, move), permissions: current.settings)
        return SessionPermissionGrant(revision: current.revision, settings: current.settings, context: context)
    }

    func moveSession(_ s: CampSession, to target: CampSource, block: AccountBlock, queueID: String, state: AccountTurnState) async {
        var record = SessionMove(id: UUID().uuidString.lowercased(), from: s.id, to: target.id + ":" + s.sessionID, provider: s.provider, sessionID: s.sessionID,
            fromRoot: s.root, toRoot: target.root, fromLabel: s.sourceLabel, toLabel: target.label, toSourceID: target.id, kind: block.kind, resetsAt: block.resetsAt,
            attemptID: queuedPrompts.first { $0.id == queueID }?.attemptID, queueID: queueID, created: autoContinue.clock().timeIntervalSince1970)
        let grant: SessionPermissionGrant?, receipt: SessionMoveReceipt
        do {
            try autoContinue.save(record)
            grant = try await movedGrant(s, record)
            receipt = try await sessionMove(moveRequest(record, strip: false))
            guard receipt.moveID == record.id, receipt.provider == s.provider, receipt.sessionID == s.sessionID else { throw CampError.message("The session move returned another session") }
        } catch {
            record.phase = "failed"; record.error = error.localizedDescription
            try? autoContinue.save(record)
            moveFailed(s, queueID: queueID, state: state, message: error.localizedDescription)
            return
        }
        record.to = receipt.to.id; record.toRoot = receipt.to.root; record.toSourceID = receipt.to.sourceID
        record.recorded = receipt.attemptRecorded; record.hadOutput = receipt.attemptHadOutput; record.phase = "moved"
        do { try autoContinue.save(record) } catch { banner = "Camp couldn't save the session move: " + error.localizedDescription }
        commitMove(record, grant: grant, path: receipt.to.path ?? "", resume: true)
    }

    // The source copy is fenced now, so Camp's records follow the new key:
    // board column, model choices, context drafts, permissions, queue and
    // notifications. Each step can run again after a crash.
    func commitMove(_ record: SessionMove, grant: SessionPermissionGrant?, path: String, resume: Bool) {
        var record = record
        let old = sessions.first { $0.id == record.from }
        if !sessions.contains(where: { $0.id == record.to }), let old {
            sessions = (sessions + [movedSession(old, record, path: path)]).sorted { $0.updated > $1.updated }
        }
        rekeySession(from: record.from, to: record.to, grant: grant)
        if let queueID = record.queueID, let index = queuedPrompts.firstIndex(where: { $0.id == queueID }) {
            let item = Self.continuation(of: queuedPrompts[index], recorded: record.recorded, output: record.hadOutput)
            queuedPrompts[index] = item
            record.queueID = item.id; record.continuationID = item.attemptID
            saveQueue()
        }
        record.phase = "committed"
        do { try autoContinue.save(record) } catch { banner = "Camp couldn't save the session move: " + error.localizedDescription }
        movingSessions.remove(record.from)
        refreshMoveIndex()
        let title = sessions.first { $0.id == record.to }?.title ?? old?.title ?? ""
        notifications.record(key: "move:" + record.id, sessionID: record.to, title: title, kind: "info",
                             note: "Continued on " + record.toLabel, detail: AutoContinue.dividerText(record))
        if selectedID == record.from {
            // The chat stays put: the new copy holds the same history, minus a
            // prompt the old account never recorded.
            if !record.recorded, let attempt = record.attemptID, let index = messages.firstIndex(where: { $0.id == attempt }) { messages.removeSubrange(index...) }
            selectedID = record.to
            observeHistory()
        }
        sharing.localChanged()
        guard resume else { return }
        enabledQueues.insert(record.to)
        if let target = sources.first(where: { $0.id == record.toSourceID }), profileBusy(target) { parkedQueues.insert(record.to) }
        else { runNextQueued(sessionID: record.to) }
    }

    func rekeySession(from: String, to: String, grant: SessionPermissionGrant?) {
        func carry<Value>(_ values: inout [String: Value]) -> Bool {
            guard let value = values.removeValue(forKey: from) else { return false }
            if values[to] == nil { values[to] = value }
            return true
        }
        if carry(&stages) { saveStages() }
        if carry(&modelChoices) { saveModelChoices() }
        if carry(&modelTuning) { saveModelTuning() }
        _ = carry(&drafts)
        do {
            try mentions.rekey(from: from, to: to)
            try sessionPermissions.rekey(from: from, to: to, grant: grant)
        } catch { banner = "Camp couldn't carry this session's settings to the other account: " + error.localizedDescription }
        var queueChanged = false
        for index in queuedPrompts.indices where queuedPrompts[index].sessionID == from { queuedPrompts[index].sessionID = to; queueChanged = true }
        if queueChanged { saveQueue() }
        if enabledQueues.remove(from) != nil { enabledQueues.insert(to) }
        notifications.rekey(from: from, to: to)
        autoContinue.rekeyWaiting(from: from, to: to)
        if let project = projects.assignments[from], projects.assignments[to] == nil {
            Task { try? await projects.assign(to, to: project) }
        }
    }
    func refreshMoveIndex() {
        let index = autoContinue.moveIndex()
        guard index.away != movedAway || index.current != moveTargets else { return }
        movedAway = index.away; moveTargets = index.current
        filterRevision += 1; objectWillChange.send()
    }

    // The move couldn't happen: the turn stops as it would without
    // auto-continue, with the reason.
    func moveFailed(_ s: CampSession, queueID: String, state: AccountTurnState, message: String) {
        movingSessions.remove(s.id)
        if let index = queuedPrompts.firstIndex(where: { $0.id == queueID }) {
            queuedPrompts[index].state = state == .unsent ? "waiting" : "needsReview"; saveQueue()
        }
        pauseQueue(s.id, true)
        move(s.id, .attention)
        if selectedID == s.id { banner = message }
        notifications.record(key: "move-failed:" + queueID, sessionID: s.id, title: s.title, kind: "attention")
    }
    // Every account is at its limit: the card asks for attention and its
    // queue resumes on its own once a reset passes.
    func waitForAccount(_ s: CampSession, queueID: String, state: AccountTurnState) {
        movingSessions.remove(s.id)
        if let index = queuedPrompts.firstIndex(where: { $0.id == queueID }) {
            if case .sent(true, let output) = state { queuedPrompts[index] = Self.continuation(of: queuedPrompts[index], recorded: true, output: output) }
            else { queuedPrompts[index].state = "waiting" }
            saveQueue()
        }
        pauseQueue(s.id, true)
        let reset = autoContinue.firstReset(s.provider, sources: sources)
        autoContinue.wait(s.id, until: reset)
        move(s.id, .attention)
        if selectedID == s.id { showBanner(autoContinue.waitingText(s.provider, reset: reset), tone: .error) }
        notifications.record(key: "accounts:" + queueID, sessionID: s.id, title: s.title, kind: "attention")
        scheduleAccountResume()
    }
    func scheduleAccountResume() {
        accountResume?.cancel(); accountResume = nil
        guard let next = autoContinue.waiting.values.filter({ $0 > 0 }).min() else { return }
        let delay = max(1, next - autoContinue.clock().timeIntervalSince1970 + 2)
        accountResume = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.accountResume = nil
            self?.resumeAfterReset()
        }
    }
    // Waiting sessions run their queues again once an account is free.
    func resumeAfterReset() {
        for id in autoContinue.waiting.keys.sorted() {
            guard let s = sessions.first(where: { $0.id == id }) else { autoContinue.stopWaiting(id); continue }
            guard autoContinue.anyFree(s.provider, sources: sources) else { continue }
            autoContinue.stopWaiting(id)
            enabledQueues.insert(id); runNextQueued(sessionID: id)
        }
        scheduleAccountResume()
    }
    // A continuation parked on a busy profile starts once it frees up.
    func resumeParkedQueues() {
        for id in parkedQueues.sorted() {
            guard let s = sessions.first(where: { $0.id == id }), let source = sources.first(where: { $0.id == s.sourceID }) else { parkedQueues.remove(id); continue }
            guard !profileBusy(source) else { continue }
            parkedQueues.remove(id); runNextQueued(sessionID: id)
        }
    }

    // The new account refused the moved encrypted history: the helper copies
    // the session again without it, and Camp retries once.
    func retryWithoutEncryptedHistory(_ record: SessionMove, session s: CampSession, queueID: String) async {
        var record = record
        do {
            let receipt = try await sessionMove(moveRequest(record, strip: true))
            guard receipt.moveID == record.id else { throw CampError.message("The session move returned another session") }
            record.stripped = true
            try autoContinue.save(record)
        } catch {
            moveFailed(s, queueID: queueID, state: .sent(accepted: true, output: false), message: error.localizedDescription)
            return
        }
        movingSessions.remove(s.id)
        if let index = queuedPrompts.firstIndex(where: { $0.id == queueID }) { queuedPrompts[index].state = "waiting"; saveQueue() }
        enabledQueues.insert(s.id)
        runNextQueued(sessionID: s.id)
    }

    // Finishes moves a quit or crash interrupted. The queue stays paused so
    // the continuation waits for a look.
    func recoverSessionMoves() {
        guard !movesRecovered else { return }
        movesRecovered = true
        for record in autoContinue.moves where ["planned", "moved"].contains(record.phase) {
            Task { await recoverMove(record) }
        }
        if !autoContinue.waiting.isEmpty { scheduleAccountResume() }
    }
    func recoverMove(_ record: SessionMove) async {
        var record = record
        do {
            var grant: SessionPermissionGrant?
            if let old = sessions.first(where: { $0.id == record.from }) { grant = try await movedGrant(old, record) }
            if record.phase == "planned" {
                let receipt = try await sessionMove(moveRequest(record, strip: false))
                record.to = receipt.to.id; record.toRoot = receipt.to.root; record.toSourceID = receipt.to.sourceID
                record.recorded = receipt.attemptRecorded; record.hadOutput = receipt.attemptHadOutput; record.phase = "moved"
                try autoContinue.save(record)
            }
            commitMove(record, grant: grant, path: "", resume: false)
        } catch {
            record.phase = "failed"; record.error = error.localizedDescription
            try? autoContinue.save(record)
        }
    }
    // Account names and usage are read once a provider has two local
    // profiles to choose between, then again before a move when old.
    func checkAccounts() {
        guard !accountsChecked, autoContinue.enabled else { return }
        let profiles = sources.filter { $0.backend == nil }
        guard Dictionary(grouping: profiles, by: \.provider).values.contains(where: { $0.count > 1 }) else { return }
        accountsChecked = true
        Task { await autoContinue.refresh(sources); resumeAfterReset() }
    }

    func moveDividers(_ s: CampSession) -> SessionMoveDividers {
        guard !s.isCloud, !s.isPlan else { return SessionMoveDividers() }
        let chain = autoContinue.chain(to: s.id)
        var result = SessionMoveDividers()
        for move in chain {
            let text = AutoContinue.dividerText(move)
            if let id = move.continuationID, let message = messages.first(where: { $0.role == "user" && ($0.id == id || $0.clientID == id) }) {
                result.anchored[message.id] = text
            } else if move.id == chain.last?.id, queued(s).contains(where: { $0.attemptID != nil && $0.attemptID == move.continuationID }) {
                result.trailing.append(text)
            }
        }
        return result
    }
}

// One line in the chat where the session continued on another account.
struct SessionMoveDivider: View {
    let text: String
    var body: some View {
        HStack(spacing: 10) {
            Rectangle().fill(campInk.opacity(0.12)).frame(height: 1)
            Label(text, systemImage: "arrow.triangle.branch").font(.system(size: 11)).foregroundStyle(campMuted)
                .fixedSize(horizontal: false, vertical: true).layoutPriority(1)
            Rectangle().fill(campInk.opacity(0.12)).frame(height: 1)
        }.accessibilityElement(children: .combine)
    }
}
