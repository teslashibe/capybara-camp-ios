import SwiftUI
import AppKit

// What the New session sheet holds, so leaving it to add a key and coming
// back keeps what the user typed.
struct NewSessionDraft: Identifiable, Equatable {
    let id = UUID()
    var sourceID: String
    var cwd: String
    var model = ""
    var prompt = ""
    var editable = false
}

extension CampStore {
    // Any Codex profile can start a thread, model provider profiles included.
    // Claude still needs a session id before its first turn.
    var newSessionProfiles: [CampSource] { sources.filter { $0.provider == "Codex" } }
    // "Can edit this folder": Codex works in the project with the sandbox
    // limited to it, and asks the user before anything outside it.
    static let newSessionEditPermissions = PermissionSettings(sandbox: "workspace-write", approval: "on-request", reviewer: "user")
    func newSession(_ sourceID: String? = nil) {
        let profiles = newSessionProfiles
        let current = selected.flatMap { $0.isCloud || $0.isPlan ? nil : $0 }
        let source = sourceID.flatMap { id in profiles.first { $0.id == id } } ?? current.flatMap { s in profiles.first { $0.id == s.sourceID } } ?? profiles.first
        newSessionError = ""; newSessionNeedsKey = nil; pendingNewSession = nil
        newSessionSheet = NewSessionDraft(sourceID: source?.id ?? "", cwd: current?.cwd ?? recentProjectFolders().first ?? "")
    }
    func recentProjectFolders(limit: Int = 6) -> [String] {
        var seen = Set<String>(), result: [String] = []
        for session in sessions where !session.isCloud && !session.isPlan && session.cwd.hasPrefix("/") && seen.insert(session.cwd).inserted {
            var directory: ObjCBool = false
            if FileManager.default.fileExists(atPath: session.cwd, isDirectory: &directory), directory.boolValue { result.append(session.cwd) }
            if result.count == limit { break }
        }
        return result
    }
    // A provider profile's models: the scanned catalog, or the list Model
    // providers saved before the next scan.
    func newSessionModels(_ sourceID: String) -> [ModelOption] {
        if let catalog = modelCatalogs[sourceID]?.filter(\.showInPicker), !catalog.isEmpty { return catalog }
        guard let source = sources.first(where: { $0.id == sourceID }), source.backend != nil,
              let profile = modelProviders.profiles.first(where: { $0.sourceID == sourceID }) else { return [] }
        return profile.models.map { ModelOption(id: $0.id, label: $0.label, efforts: $0.efforts, defaultEffort: $0.defaultEffort ?? "") }
    }
    // A provider profile always names a model; an ordinary Codex profile can
    // leave it to its own config.
    func defaultNewSessionModel(_ sourceID: String) -> String {
        guard sources.first(where: { $0.id == sourceID })?.backend != nil else { return "" }
        return newSessionModels(sourceID).first?.id ?? ""
    }
    // A missing provider key, found before the user writes the first message.
    func newSessionMissingKey(_ source: CampSource?) -> ModelProviderKeyMissing? {
        guard let source, let backend = source.backend, backend.keyRequired, !ModelProviderKeys.store.contains(account: backend.keyAccount) else { return nil }
        return ModelProviderKeyMissing(profile: source.root, provider: backend.providerName)
    }
    // Leaves the sheet for the key form and comes back once the key is saved.
    func addKeyForNewSession(_ draft: NewSessionDraft, missing: ModelProviderKeyMissing) {
        pendingNewSession = draft
        showModelProviders(profile: missing.profile, replaceKey: true)
    }
    func resumeNewSession(after profile: ProviderProfile) {
        guard let draft = pendingNewSession, sources.first(where: { $0.id == draft.sourceID })?.root == profile.profile else { return }
        pendingNewSession = nil
        sourceSheet = false
        Task { try? await Task.sleep(for: .milliseconds(350)); newSessionError = ""; newSessionNeedsKey = nil; newSessionSheet = draft }
    }
    func newSessionBusyReason(_ source: CampSource) -> String? {
        if conversations.count + planning.activeCount + cloud.worker.activePlanningCount >= 4 { return "Camp is already running 4 turns. Wait for one to finish" }
        if planning.uses(source.provider) || cloud.worker.usesPlanningProvider(source.provider) { return "Codex is busy planning. Wait for the plan to finish" }
        if conversations.values.contains(where: { $0.session.provider == source.provider && $0.session.root == source.root }) { return "This profile is busy. Wait for its current turn to finish" }
        return nil
    }
    // Cancel stops a start that hasn't reached Codex's thread yet; a thread
    // Codex already made stays on the board, stopped, and doesn't open.
    func cancelNewSession() {
        newSessionSheet = nil
        guard let id = newSessionStarting else { return }
        newSessionStarting = nil
        conversations[id]?.stop()
    }

    @discardableResult
    func startNewSession(_ source: CampSource, cwd: String, model: String, prompt: String, editable: Bool = false) -> Bool {
        newSessionError = ""; newSessionNeedsKey = nil
        guard newSessionStarting == nil else { return false }
        guard source.provider == "Codex", sources.contains(where: { $0.id == source.id && $0.root == source.root }) else { newSessionError = "Choose a Codex profile"; return false }
        var directory: ObjCBool = false
        guard cwd.hasPrefix("/"), FileManager.default.fileExists(atPath: cwd, isDirectory: &directory), directory.boolValue else { newSessionError = "Choose a project folder on this Mac"; return false }
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { newSessionError = "Write the first message"; return false }
        if let busy = newSessionBusyReason(source) { newSessionError = busy; return false }
        if let missing = newSessionMissingKey(source) { newSessionError = missing.localizedDescription; newSessionNeedsKey = missing; return false }
        let title = String((text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text).prefix(80))
        func session(_ id: String, sessionID: String) -> CampSession {
            CampSession(id: id, sessionID: sessionID, provider: source.provider, sourceID: source.id, sourceLabel: source.label, root: source.root,
                title: title, cwd: cwd, updated: Date().timeIntervalSince1970, path: "", accountID: "", archived: false, model: model, backend: source.backend)
        }
        // Codex chooses the thread id. Until its session event arrives the run
        // waits under a placeholder that no list shows.
        let placeholder = session("new:" + UUID().uuidString.lowercased(), sessionID: "")
        var current = placeholder
        let settings = Self.newSessionEditPermissions
        var approved: ExecutionContext?
        let run = LocalConversation(session: placeholder, history: [], prompt: prompt)
        run.sessionCreated = { [weak self, weak run] id in
            guard let self, let run, self.conversations[current.id]?.id == run.id else { return }
            let created = session(source.id + ":" + id, sessionID: id)
            self.conversations.removeValue(forKey: current.id)
            current = created
            if !self.sessions.contains(where: { $0.id == created.id }) { self.sessions.insert(created, at: 0) }
            self.conversations[created.id] = run
            if !model.isEmpty { self.rememberModel(model, for: created.id) }
            // The session keeps the folder access it started with.
            if let approved {
                do { try self.sessionPermissions.save(SessionPermissionGrant(settings: settings, context: approved), for: created.id) }
                catch { self.banner = "Camp couldn't keep this session's permissions. Set them again in Permissions" }
            }
            guard self.newSessionStarting == placeholder.id else { return }
            self.newSessionStarting = nil; self.newSessionSheet = nil
            self.open(created)
        }
        run.changed = { [weak self, weak run] in
            guard let self, let run, self.conversations[current.id]?.id == run.id else { return }
            if !run.steering, let restored = run.takePendingSteer() { self.restoreControlDraft(restored, for: current.id) }
            if self.view == "Chat", let selected = self.selected, self.conversation(selected)?.id == run.id {
                if self.messages != run.messages { self.messages = run.messages }
                if self.banner != run.notice { self.banner = run.notice }
                self.objectWillChange.send()
            }
        }
        run.completed = { [weak self, weak run] result in
            guard let self, let run, self.conversations[current.id]?.id == run.id else { return }
            self.conversations.removeValue(forKey: current.id)
            guard run.providerSessionID != nil else {
                // Codex never started the thread. Keep the sheet and its text;
                // after Cancel there is nothing to report.
                guard self.newSessionStarting == placeholder.id else { return }
                self.newSessionStarting = nil
                self.newSessionError = result.message.isEmpty ? "Codex stopped before starting the session" : result.message
                return
            }
            if let restored = run.takePendingSteer() { self.restoreControlDraft(restored, for: current.id) }
            if self.selectedID == current.id { self.messages = run.messages; self.banner = result.message }
            self.move(current.id, .attention)
            if result.state != "cancelled" {
                self.notifications.record(key: "turn:" + placeholder.id, sessionID: current.id, title: current.title,
                    kind: result.state == "completed" ? "finished" : "attention", messageID: run.messages.last(where: { $0.role == "assistant" })?.id)
            }
            // The feed shows the thread once Codex commits it; a rescan confirms it.
            self.refresh()
            self.sharing.localChanged(); self.cloud.worker.scan(); self.planning.drain()
        }
        func launch(_ context: ExecutionContext?) throws {
            try run.start(prompt: prompt, model: model, tuning: ModelTuning(), mode: context == nil ? .chat : .implementation, executionApproved: context != nil,
                newSession: true, executionContext: context?.fingerprint ?? "", permissions: context == nil ? nil : settings, makeProcess: conversationProcess)
            conversations[placeholder.id] = run
        }
        func failed(_ error: Error) {
            newSessionError = error.localizedDescription
            if let missing = error as? ModelProviderKeyMissing { newSessionNeedsKey = missing }
        }
        guard editable else {
            do { try launch(nil) } catch { failed(error); return false }
            newSessionStarting = placeholder.id
            return true
        }
        // Folder access needs an approved execution context, read from the
        // profile and project before the first turn, as Permissions does.
        newSessionStarting = placeholder.id
        Task {
            do {
                let context = try await self.inspectExecution(placeholder, permissions: settings)
                guard self.newSessionStarting == placeholder.id else { return }
                approved = context
                try launch(context)
            } catch {
                guard self.newSessionStarting == placeholder.id else { return }
                self.newSessionStarting = nil; failed(error)
            }
        }
        return true
    }
}

struct NewSessionView: View {
    @ObservedObject var store: CampStore
    let draft: NewSessionDraft
    @State private var sourceID = ""
    @State private var cwd = ""
    @State private var model = ""
    @State private var prompt = ""
    @State private var editable = false
    @State private var folders: [String] = []
    @FocusState private var promptFocused: Bool
    var profiles: [CampSource] { store.newSessionProfiles }
    var source: CampSource? { profiles.first { $0.id == sourceID } }
    var models: [ModelOption] { store.newSessionModels(sourceID) }
    var starting: Bool { store.newSessionStarting != nil }
    var missingKey: ModelProviderKeyMissing? { store.newSessionMissingKey(source) }
    // Why Start is off, when the reason isn't plain from the form.
    var blocked: String? {
        if let missingKey { return missingKey.localizedDescription }
        if source?.backend != nil && models.isEmpty { return "Choose at least one model for \(source?.label ?? "this profile") in Model providers" }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("New session").font(.title2)
                Spacer()
                Button { store.cancelNewSession() } label: { Image(systemName: "xmark").frame(width: 28, height: 28) }.buttonStyle(.plain)
                    .help("Close").accessibilityLabel("Close").keyboardShortcut(prompt.isEmpty ? KeyboardShortcut.cancelAction : nil)
            }
            if profiles.isEmpty {
                Text("New sessions run in Codex, so add a model provider or a Codex profile first").font(.system(size: 12)).foregroundStyle(campMuted)
                HStack {
                    Button("Add a model provider") { store.showModelProviders(adding: true) }
                    Spacer()
                    Button("Close") { store.cancelNewSession() }
                }.font(.system(size: 12))
            } else {
                form
            }
        }.padding(26).frame(width: 540).background(campCream).foregroundStyle(campInk).tint(campGreen)
            .onAppear {
                folders = store.recentProjectFolders()
                cwd = draft.cwd
                select(draft.sourceID)
                if !draft.model.isEmpty { model = draft.model }
                prompt = draft.prompt; editable = draft.editable
                promptFocused = true
            }
            // Saved model lists stand in for catalogs the next scan hasn't brought.
            .task { if profiles.contains(where: { $0.backend != nil }) && store.modelProviders.profiles.isEmpty { await store.modelProviders.refresh() } }
            .onChange(of: models.map(\.id)) { _, ids in if !model.isEmpty && !ids.contains(model) || model.isEmpty { model = store.defaultNewSessionModel(sourceID) } }
    }

    @ViewBuilder private var form: some View {
        HStack(alignment: .top, spacing: 10) {
            CampSettingsField("Profile") {
                CampDropdown(title: source.map(profileTitle) ?? "Choose a profile", accessibilityLabel: "Profile", entries: profileEntries)
            }
            CampSettingsField("Model") { CampDropdown(title: modelTitle, accessibilityLabel: "Model", entries: modelEntries) }
        }
        CampSettingsField("Project folder") {
            CampDropdown(title: cwd.isEmpty ? "Choose a folder" : abbreviatedHome(cwd), accessibilityLabel: "Project folder", icon: "folder", entries: folderEntries)
        }
        VStack(alignment: .leading, spacing: 4) {
            Text("First message").font(.system(size: 10)).foregroundStyle(campMuted)
            TextEditor(text: $prompt).font(.system(size: 13)).scrollContentBackground(.hidden).frame(height: 110).padding(8).background(.white)
                .clipShape(RoundedRectangle(cornerRadius: 10)).overlay(RoundedRectangle(cornerRadius: 10).stroke(campInk.opacity(0.13)))
                .overlay(alignment: .topLeading) {
                    if prompt.isEmpty {
                        Text("What should Codex work on?").font(.system(size: 13)).foregroundStyle(campMuted).padding(.horizontal, 13).padding(.vertical, 8).allowsHitTesting(false)
                    }
                }
                .focused($promptFocused).accessibilityLabel("First message")
        }
        VStack(alignment: .leading, spacing: 8) {
            CampSegmentedControl(options: [(false, "Chat only"), (true, "Can edit this folder")], selection: $editable).accessibilityLabel("What Codex can do")
            Text(editable ? "Codex can edit files and run commands in this folder, and asks before anything outside it" : "Codex answers in chat and can't change files or run commands until you allow it in Permissions")
                .font(.system(size: 11)).foregroundStyle(campMuted).fixedSize(horizontal: false, vertical: true)
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading).background(campGreen.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 9))
        if let notice = store.newSessionError.isEmpty ? blocked : store.newSessionError {
            HStack(alignment: .firstTextBaseline) {
                Label(notice, systemImage: "exclamationmark.circle").font(.system(size: 12)).foregroundStyle(campWarning).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Spacer()
                if let missing = store.newSessionNeedsKey ?? missingKey { Button("Add key") { store.addKeyForNewSession(current, missing: missing) }.font(.system(size: 12)) }
                else if source?.backend != nil && models.isEmpty { Button("Open Model providers") { store.showModelProviders(profile: source?.root) }.font(.system(size: 12)) }
            }
        }
        HStack {
            if starting { ProgressView().controlSize(.small); Text("Starting the session…").font(.system(size: 12)).foregroundStyle(campMuted) }
            Spacer()
            Button("Cancel") { store.cancelNewSession() }
            Text("⌘↩").font(.system(size: 11)).foregroundStyle(campMuted).accessibilityHidden(true)
            Button("Start session") { start() }.buttonStyle(.borderedProminent).tint(campGreen).keyboardShortcut(.return, modifiers: .command)
                .disabled(starting || source == nil || cwd.isEmpty || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || blocked != nil)
        }
    }

    private var current: NewSessionDraft { NewSessionDraft(sourceID: sourceID, cwd: cwd, model: model, prompt: prompt, editable: editable) }
    // Provider profiles show their own name; an ordinary profile shows its folder.
    private func profileTitle(_ profile: CampSource) -> String {
        profile.backend == nil ? "Codex · \(abbreviatedHome(profile.root))" : profile.label
    }
    private var profileEntries: [CampMenuEntry] {
        profiles.map { profile in CampMenuEntry(title: profileTitle(profile), checked: profile.id == sourceID, action: { select(profile.id) }) }
            + [CampMenuEntry(title: "Add a model provider…", action: { store.showModelProviders(adding: true) })]
    }
    private var modelTitle: String {
        if model.isEmpty { return source?.backend == nil ? "Profile default" : "Choose models" }
        return models.first { $0.id == model }?.label ?? model
    }
    private var modelEntries: [CampMenuEntry] {
        var result: [CampMenuEntry] = []
        if source?.backend == nil { result.append(CampMenuEntry(title: "Profile default", checked: model.isEmpty, action: { model = "" })) }
        result += models.map { option in CampMenuEntry(title: option.label, checked: option.id == model, action: { model = option.id }) }
        if result.isEmpty { result.append(CampMenuEntry(title: "Choose models in Model providers…", action: { store.showModelProviders(profile: source?.root) })) }
        return result
    }
    private var folderEntries: [CampMenuEntry] {
        var result = folders.map { folder in CampMenuEntry(title: abbreviatedHome(folder), checked: folder == cwd, action: { cwd = folder }) }
        if !cwd.isEmpty && !folders.contains(cwd) { result.insert(CampMenuEntry(title: abbreviatedHome(cwd), checked: true, action: {}), at: 0) }
        result.append(CampMenuEntry(title: "Choose another folder…", action: chooseFolder))
        return result
    }
    private func select(_ id: String) {
        sourceID = profiles.contains { $0.id == id } ? id : profiles.first?.id ?? ""
        model = store.defaultNewSessionModel(sourceID)
        store.newSessionError = ""; store.newSessionNeedsKey = nil
    }
    private func chooseFolder() {
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.allowsMultipleSelection = false
        panel.message = "Choose the project folder for this session"
        if !cwd.isEmpty { panel.directoryURL = URL(fileURLWithPath: cwd) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        cwd = url.path
    }
    private func start() {
        guard let source else { return }
        store.startNewSession(source, cwd: cwd, model: model, prompt: prompt, editable: editable)
    }
}
