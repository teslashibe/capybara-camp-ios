import SwiftUI
import AppKit

struct CampConnectionButton: View {
    @ObservedObject var cloud: CampConnection
    let open: () -> Void
    var body: some View {
        Button(action: open) {
            Label(cloud.signedIn ? (cloud.camps.first { $0.id == cloud.selectedCampId }?.name ?? "Camp") : "Connect a Camp", systemImage: cloud.signedIn ? "person.2" : "network")
                .font(.system(size: 12)).lineLimit(1)
        }.help(cloud.status)
    }
}

struct CampConnectionView: View {
    @ObservedObject var cloud: CampConnection
    // Opened on top of another sheet, Your Camp must fit inside it.
    var size = CGSize(width: 620, height: 640)
    // Opens a shared session by id so its transcript can be checked.
    var openSession: ((String) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var projectName = ""
    @State private var inviteEmail = ""
    @State private var inviteRole = "editor"
    @State private var generatedInvitation = ""
    @State private var working = false
    @State private var confirmSignOut = false

    var current: CloudCamp? { cloud.camps.first { $0.id == cloud.selectedCampId } }
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Text("Your Camp").font(.system(size: 23, weight: .semibold))
                Spacer()
                if cloud.busy || working { ProgressView().controlSize(.small) }
                Button { dismiss() } label: { Image(systemName: "xmark").frame(width: 28, height: 28) }
                    .buttonStyle(.plain).help("Close").accessibilityLabel("Close Camp settings").keyboardShortcut(.cancelAction)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    if cloud.signedIn { connected } else { CampSignInForm(cloud: cloud, primary: true) }
                    if !cloud.error.isEmpty {
                        CampErrorText(cloud.error, size: 12)
                            .textSelection(.enabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
        }.padding(26).frame(width: size.width, height: size.height).background(campCream)
    }

    var connected: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 5) {
                Text(cloud.email).font(.system(size: 13, weight: .medium))
                Text(cloud.status).font(.system(size: 12)).foregroundStyle(campMuted)
                Text(cloud.server).font(.system(size: 11)).foregroundStyle(campMuted).textSelection(.enabled)
            }
            CampWorkerStatusView(worker: cloud.worker, openTranscript: openSession.map { open in { open($0.request.sessionId) } })
            CampMembershipForm(cloud: cloud)
            if let current {
                Divider()
                Text("Projects").font(.headline)
                ForEach(cloud.projects) { project in Label(project.name, systemImage: "folder").font(.system(size: 12)) }
                if current.role != "viewer" {
                    HStack {
                        TextField("New project name", text: $projectName)
                        Button("Add project") { let name = projectName; run { await cloud.createProject(name: name); projectName = "" } }
                            .disabled(working || projectName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                Divider()
                Text("People").font(.headline)
                ForEach(cloud.members) { member in
                    HStack { Label(member.name, systemImage: "person.crop.circle"); Spacer(); Text(member.role.capitalized).foregroundStyle(campMuted) }.font(.system(size: 12))
                }
                if current.role == "owner" {
                    HStack {
                        TextField("Invite by email", text: $inviteEmail).textContentType(.emailAddress)
                        Picker("Role", selection: $inviteRole) { Text("Editor").tag("editor"); Text("Viewer").tag("viewer") }.labelsHidden().frame(width: 100)
                        Button("Invite") { run { generatedInvitation = await cloud.invite(email: inviteEmail, role: inviteRole) ?? "" } }
                            .disabled(working || inviteEmail.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                    if !generatedInvitation.isEmpty {
                        HStack {
                            Text("Invitation ready for \(inviteEmail)").font(.system(size: 12))
                            Spacer()
                            Button("Copy invitation") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(generatedInvitation, forType: .string) }
                        }
                        Text("Send the token privately. Your teammate signs in with the invited email, then chooses Join Camp.")
                            .font(.system(size: 11)).foregroundStyle(campMuted)
                    }
                }
            }
            Divider()
            HStack {
                if cloud.loginExpired { Button("Sign in again") { cloud.signInAgain() }.disabled(working) }
                Button("Sign out of Camp", role: .destructive) { confirmSignOut = true }.disabled(working)
            }
        }.textFieldStyle(.roundedBorder)
            .confirmationDialog("Sign out of Camp?", isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button("Sign out", role: .destructive) { run { await cloud.signOut() } }
                // Staying signed in lets the waiting changes finish syncing.
                Button(cloud.unsyncedChanges > 0 ? "Stay signed in" : "Cancel", role: .cancel) {}
            } message: { Text(CampConnection.signOutMessage(unsynced: cloud.unsyncedChanges)) }
    }
    private func run(_ operation: @escaping @MainActor () async -> Void) {
        guard !working else { return }; working = true
        Task { await operation(); working = false }
    }
}

// The same controls power first-run setup and Camp settings. Neither form
// grants access to provider accounts or publishes any local sessions.
struct CampSignInForm: View {
    @ObservedObject var cloud: CampConnection
    // Return sends the code or signs in where this form is the sheet's main
    // task. Embedded elsewhere, the host keeps its own default button.
    var primary = false
    @State private var resent = false
    @State private var otherServer = false
    // Most people use the hosted Camp; a team server stays one click away.
    private var showsServer: Bool { otherServer || cloud.server != CampConnection.defaultServer }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect to your shared Camp").font(.headline)
            Text("Sign in to your team's server to share selected sessions. Your local Codex and Claude logins stay on this Mac.")
                .font(.system(size: 12)).foregroundStyle(campMuted)
            if showsServer {
                TextField("Camp server", text: $cloud.server).textContentType(.URL)
                    .accessibilityLabel("Camp server address").disabled(cloud.codeRequested || cloud.busy)
            }
            TextField("Email address", text: $cloud.email).textContentType(.emailAddress)
                .accessibilityLabel("Camp email address").disabled(cloud.codeRequested || cloud.busy)
            if cloud.codeRequested {
                Text((resent ? "We sent a new code to \(cloud.email)" : "Enter the code we sent to \(cloud.email)") + " · It expires in 10 minutes")
                    .font(.system(size: 12)).foregroundStyle(campMuted)
                TextField("Email code", text: $cloud.code).textContentType(.oneTimeCode)
                    .accessibilityLabel("Email verification code").disabled(cloud.busy)
                HStack {
                    Button("Use a different address") { cloud.codeRequested = false; cloud.code = ""; cloud.error = ""; resent = false }.disabled(cloud.busy)
                    Button("Resend code") { Task { await cloud.sendCode(); resent = cloud.codeRequested && cloud.error.isEmpty } }.disabled(cloud.busy)
                    Spacer()
                    Button("Sign in") { Task { await cloud.verifyCode() } }
                        .buttonStyle(.borderedProminent).tint(campGreen).keyboardShortcut(primary ? KeyboardShortcut.defaultAction : nil).disabled(cloud.busy || cloud.code.isEmpty)
                }
            } else {
                HStack {
                    Button("Send sign-in code") { Task { await cloud.sendCode() } }
                        .buttonStyle(.borderedProminent).tint(campGreen).keyboardShortcut(primary ? KeyboardShortcut.defaultAction : nil).disabled(cloud.busy || cloud.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    if !showsServer { Button("Use a different server") { otherServer = true }.disabled(cloud.busy) }
                }
            }
        }.textFieldStyle(.roundedBorder)
    }
}

struct CampMembershipForm: View {
    @ObservedObject var cloud: CampConnection
    @State private var campName = ""
    @State private var invitation = ""
    @State private var working = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !cloud.camps.isEmpty {
                Picker("Camp", selection: Binding(get: { cloud.selectedCampId }, set: { id in run { await cloud.selectCamp(id) } })) {
                    ForEach(cloud.camps) { camp in Text(camp.name).tag(camp.id) }
                }
            }
            HStack {
                TextField("New Camp name", text: $campName)
                Button("Create Camp") { let name = campName; run { await cloud.createCamp(name: name); if cloud.error.isEmpty { campName = "" } } }
                    .disabled(campName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            HStack {
                SecureField("Invitation token", text: $invitation)
                Button("Join Camp") { let token = invitation; run { await cloud.join(token: token); if cloud.error.isEmpty { invitation = "" } } }
                    .disabled(invitation.isEmpty)
            }
            if working { ProgressView().controlSize(.small) }
        }.textFieldStyle(.roundedBorder).disabled(working || cloud.busy)
    }
    private func run(_ operation: @escaping @MainActor () async -> Void) {
        guard !working else { return }; working = true; cloud.error = ""
        Task { await operation(); working = false }
    }
}

struct CloudRequestQueueView: View {
    @ObservedObject var cloud: CampConnection
    let session: CloudSession
    var items: [CloudRequest] { cloud.requests.filter { !$0.isIsolatedWork && $0.sessionId == session.id && !["completed", "failed", "cancelled"].contains($0.state) } }
    var pending: [CloudOutboxItem] { cloud.pending.filter { $0.path.contains("/sessions/\(session.id)/") } }
    var body: some View {
        CampWorkerStatusView(worker: cloud.worker, sessionID: session.id, ordinaryOnly: true, showStatus: false)
        CloudStreamApprovals(live: cloud.live, cloud: cloud, session: session)
        if !items.isEmpty || !pending.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(items) { request in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(request.promptLabel).lineLimit(2)
                            Text(Self.stateLabel(request.state, cloud: request.executionLocation == "cloud")).foregroundStyle(campMuted)
                            if let credit = cloud.requestCredit(request) { Text(credit).foregroundStyle(campMuted) }
                        }
                        Spacer()
                        if request.contentRestricted != true && request.state == "pending_approval" && request.ownerUserId == cloud.credential?.actor.userId {
                            Button("Approve") { Task { await cloud.queueAction(request: request, action: "approve") } }
                        }
                        if request.state != "outcome_unknown" {
                            Button { Task { await cloud.queueAction(request: request, action: "cancel") } } label: { Image(systemName: "xmark").frame(width: 24, height: 24) }
                                .help("Cancel request").accessibilityLabel("Cancel request")
                        }
                    }
                }
                ForEach(pending) { item in
                    HStack(alignment: .top) {
                        let waiting = item.state == "pending" || item.state == "sending"
                        Label(waiting ? "Saved on this Mac · Waiting to sync" : "Needs review · \(item.problem)", systemImage: waiting ? "clock" : "exclamationmark.circle")
                            .foregroundStyle(campMuted)
                        Spacer()
                        if ["failed", "conflict"].contains(item.state) {
                            Button { Task { await cloud.discardSessionChange(item) } } label: { Image(systemName: "xmark").frame(width: 24, height: 24) }
                                .help("Dismiss").accessibilityLabel("Dismiss unsent change")
                        }
                    }
                }
            }.font(.system(size: 11)).padding(12).background(campInk.opacity(0.035)).clipShape(RoundedRectangle(cornerRadius: 9))
        }
    }
    // Every request state reads as a sentence; raw states never reach the queue.
    static func stateLabel(_ state: String, cloud: Bool) -> String {
        let location = cloud ? "in the cloud" : "on the owner's Mac"
        switch state {
        case "pending_approval": return "Waiting for the session owner's approval"
        case "queued": return "Queued \(location)"
        case "claimed": return "Starting \(location)"
        case "started": return "Running \(location)"
        case "cancel_requested": return "Stopping \(location)"
        case "outcome_unknown": return campStateLabel(state) + " · The owner must review the transcript"
        case "completed": return "Completed"
        case "failed": return "Failed"
        case "cancelled": return "Cancelled"
        default: return "Waiting for an update"
        }
    }
}

struct CampWorkerStatusView: View {
    @ObservedObject var worker: CampLocalWorker
    var sessionID: String? = nil
    var implementationID: String? = nil
    var ordinaryOnly = false
    var showStatus = true
    // Set where the transcript isn't already on screen behind the review.
    var openTranscript: ((CloudAttempt) -> Void)? = nil
    @State private var reviewing: CloudAttempt?
    @State private var outcome: String?
    static let outcomes = ["completed", "failed", "cancelled"]
    static func outcomeLabel(_ outcome: String) -> String {
        switch outcome {
        case "completed": return "Mark as completed"
        case "failed": return "Mark as failed"
        default: return "Mark as cancelled"
        }
    }
    var items: [CloudAttempt] { worker.issues.filter { (sessionID == nil || $0.request.sessionId == sessionID) && (implementationID == nil || $0.request.implementationId == implementationID) && (!ordinaryOnly || !$0.request.isIsolatedWork) } }
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if showStatus { Label(worker.status, systemImage: "desktopcomputer").font(.system(size: 11)).foregroundStyle(campMuted) }
            ForEach(items) { attempt in
                HStack {
                    Label("Unconfirmed local execution", systemImage: "exclamationmark.circle").font(.system(size: 11))
                    Spacer()
                    Button("Review result") { reviewing = attempt }.font(.system(size: 11))
                }
            }
        }
        .sheet(item: $reviewing) { attempt in
            VStack(alignment: .leading, spacing: 18) {
                Text("Review the interrupted request").font(.headline)
                Text(attempt.request.promptLabel).lineLimit(5).font(.system(size: 12))
                Text("Check the session's transcript, then record what happened. Recording an outcome can't be undone, and the prompt won't be sent again.")
                    .font(.system(size: 12)).foregroundStyle(campMuted).fixedSize(horizontal: false, vertical: true)
                if let openTranscript {
                    Button("Open transcript", systemImage: "text.bubble") { reviewing = nil; openTranscript(attempt) }
                }
                HStack {
                    Button("Back") { reviewing = nil }.keyboardShortcut(.cancelAction)
                    Spacer()
                    ForEach(Self.outcomes, id: \.self) { value in Button(Self.outcomeLabel(value)) { outcome = value } }
                }
            }.padding(24).frame(width: 580).campWindowBehavior()
                .confirmationDialog("Record this outcome?", isPresented: Binding(get: { outcome != nil }, set: { if !$0 { outcome = nil } }), titleVisibility: .visible, presenting: outcome) { value in
                    Button(Self.outcomeLabel(value)) { Task { await worker.confirm(attempt, outcome: value); reviewing = nil } }
                    Button("Keep reviewing", role: .cancel) {}
                } message: { _ in Text("You can't change the outcome later") }
        }
    }
}

extension CampStore {
    // Opens the session a Camp request ran in: this Mac's own copy when it is
    // the source, otherwise the shared one.
    @discardableResult func openCampSession(_ id: String) -> Bool {
        guard let session = localSource(for: "camp:" + id) ?? sessions.first(where: { $0.id == "camp:" + id }) else {
            banner = "This session isn't available on this Mac"; return false
        }
        open(session); return true
    }
}

// A shared session's recent history of who asked, approved, ran and moved it.
struct SessionActivityView: View {
    @ObservedObject var cloud: CampConnection
    let session: CloudSession
    @State private var expanded = false
    @State private var entries: [CloudActivity] = []
    @State private var error = ""
    var body: some View {
        DisclosureGroup("Activity", isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 5) {
                if !error.isEmpty { CampErrorText(error) }
                else if entries.isEmpty { Text("No shared activity yet").foregroundStyle(campMuted) }
                ForEach(entries) { entry in
                    Text("\(cloud.actorLabel(entry.actorUserId) ?? "You") \(entry.action) · \(entry.createdAt.formatted(date: .abbreviated, time: .shortened))")
                        .foregroundStyle(campMuted)
                }
            }.padding(.top, 4)
        }
        .font(.system(size: 11))
        .onChange(of: expanded) { _, open in if open { load() } }
    }
    private func load() {
        Task {
            do { entries = try await cloud.activity(session: session); error = "" }
            catch is CancellationError {} catch { self.error = error.localizedDescription }
        }
    }
}
