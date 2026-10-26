import SwiftUI

struct TransferReviewView: View {
    @ObservedObject var transfer: CampTransfer
    let local: CampSession
    let session: CloudSession
    let input: CloudWorkspaceInput?
    let busy: Bool
    let permissions: Binding<PermissionSettings>
    let catalog: PermissionCatalog
    var accountLabel: String = ""
    var repositoryName: String = ""
    var history:LocalHistoryBinding? = nil
    var back: ()->Void
    @State private var selected: Set<String> = []
    @State private var approved = false
    @State private var previewPath: String?
    @State private var previewText = ""
    @State private var confirmNoChanges = false
    @State private var reviewAgain = false
    @Environment(\.dismiss) private var dismiss
    private var job: TransferReviewJob? { transfer.job?.session.id==session.id ? transfer.job : nil }
    var body: some View {
        VStack(alignment:.leading,spacing:14) {
            Text("Keep this ticket and its main conversation history").font(.system(size:12))
            if let pending=transfer.job,pending.session.id != session.id,!["complete","cancelled"].contains(pending.phase) {
                Text("Finish the move for \(pending.session.title) before starting another").font(.system(size:12))
                Button(action:back){Label("Back",systemImage:"chevron.left")}
            } else if let job {
                Text("\(local.provider) · \(accountLabel.isEmpty ? "Selected cloud account" : accountLabel)").font(.caption).foregroundStyle(campMuted)
                HStack { Label("Selected session history",systemImage:"checkmark");Spacer();Text("Revision \(job.session.transcriptRevision)") }.font(.caption)
                if let history=job.capture.history {Text("Main chat and \(history.children.count) \(history.children.count==1 ? "subagent" : "subagents")").font(.caption).foregroundStyle(campMuted)}
                if let workspace=job.workspace {
                    Text("\(workspace.repositoryName) · @\(workspace.githubLogin)").font(.caption)
                }
                Text("Pinned Git revision · \(job.capture.baseCommit.prefix(12))").font(.system(size:11,design:.monospaced))
                if let commits=job.capture.commits { TransferCommitSummaryView(commits:commits) }
                Text(Self.reviewedCount(job.capture.files.count)).font(.system(size:12,weight:.medium))
                ForEach(job.capture.files) { file in
                    HStack { Image(systemName:file.deleted ? "minus.circle" : "doc.text");Text(file.path).lineLimit(2);Spacer();Text(file.deleted ? "Deleted" : ByteCountFormatter.string(fromByteCount:Int64(file.bytes),countStyle:.file)).foregroundStyle(campMuted)
                        Button {previewText="Reading captured file";previewPath=file.path} label:{Image(systemName:"doc.text.magnifyingglass")}
                            .buttonStyle(.plain).help("Preview captured file").accessibilityLabel("Preview \(file.path)")
                    }.font(.caption)
                }
                if !job.capture.excluded.isEmpty {
                    DisclosureGroup(TransferChanges.excludedLabel(job.capture.excluded.count)) {
                        ForEach(job.capture.excluded) { file in Text("\(file.path) · \(file.label)").font(.caption).foregroundStyle(campMuted) }
                    }
                }
                Picker("Continue with",selection:.constant("Imported context")) {
                    Text("Imported context").tag("Imported context")
                    Text("Native resume · Requires compatibility check").tag("Native resume").disabled(true)
                }.font(.caption)
                Text("The provider’s hidden runtime state is not transferred").font(.caption).foregroundStyle(campMuted)
                phase(job)
            } else if let changes=transfer.changes,transfer.inspectionID==local.id {
                Text("Select the project changes to include").font(.system(size:12,weight:.medium))
                Text("Pinned Git revision · \(changes.baseCommit.prefix(12))").font(.system(size:11,design:.monospaced))
                if let ancestor=changes.remoteBaseCommit {
                    Text("\(repositoryName) · Cached remote ancestor \(ancestor.prefix(12))").font(.caption).foregroundStyle(campMuted)
                    Text(ancestor==changes.baseCommit ? "This revision is already in the cached remote history" : "Unpublished commits above this ancestor will be included for review").font(.caption).foregroundStyle(campMuted)
                    Text("Cloud preparation verifies access through your selected GitHub account").font(.caption).foregroundStyle(campMuted)
                }
                if changes.files.isEmpty { Text("No working-tree changes").font(.caption).foregroundStyle(campMuted) }
                let eligible=changes.eligiblePaths
                let hints=changes.reviewHints(selected:selected.count,hasInput:input != nil,historySynced:history?.valid==true)
                TransferSelectAllToggle(paths:eligible,selected:$selected)
                if let note=changes.selectionNote,selected.count<=TransferChanges.selectionLimit {Text(note).font(.caption).foregroundStyle(campMuted)}
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:8) {
                        ForEach(changes.files) { file in
                            HStack {
                                Toggle(isOn:Binding(get:{selected.contains(file.path)},set:{enabled in if enabled {selected.insert(file.path)} else {selected.remove(file.path)}})) {Text(file.path).lineLimit(2)}
                                    .disabled(file.excluded != nil)
                                Spacer();Text(file.detail).foregroundStyle(campMuted)
                            }.font(.caption)
                        }
                    }
                }.frame(height:min(CGFloat(changes.files.count)*38,220))
                Text("Credentials, .env files and provider folders are excluded").font(.caption).foregroundStyle(campMuted)
                HStack {
                    Button(action:back){Label("Back",systemImage:"chevron.left")}
                    Spacer()
                    Button("Review selected changes") {
                        // Nothing selected leaves every edit on this Mac; make that a choice.
                        if selected.isEmpty && !eligible.isEmpty {confirmNoChanges=true} else {capture(changes)}
                    }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(transfer.working || busy || !hints.isEmpty)
                        .confirmationDialog("Leave all local changes on this Mac?",isPresented:$confirmNoChanges,titleVisibility:.visible) {
                            Button("Continue without changes"){capture(changes)}
                            Button("Cancel",role:.cancel){}
                        } message: {Text(Self.noChangesMessage(eligible.count))}
                }
                if selected.isEmpty && !eligible.isEmpty {Text("No local changes will move").font(.caption).foregroundStyle(campMuted)}
                ForEach(hints,id:\.self) {hint in
                    if hint==TransferChanges.limitHint {CampErrorText(hint, size: 11)} else {Text(hint).font(.caption).foregroundStyle(campMuted)}
                }
            } else if transfer.working { ProgressView("Reading project changes") }
            if !transfer.error.isEmpty {
                CampErrorText(transfer.error, size: 11)
                if job==nil {Button(action:back){Label("Back",systemImage:"chevron.left")}}
                // Retrying a failure that needs a new review repeats it; the phase offers that instead.
                if job?.phase != "blocked" || job?.needsNewReview != true {
                    Button("Retry") {
                        if job==nil {Task{await transfer.inspect(local,repository:repositoryName,ref:input?.ref ?? "")}} else {transfer.retry()}
                    }.disabled(transfer.working)
                }
            }
        }
        .task {
            await transfer.restore()
            if let job,["complete","cancelled"].contains(job.phase) {await transfer.resetReview()}
            if job==nil {await transfer.inspect(local,repository:repositoryName,ref:input?.ref ?? "")}
        }
        // A new inspection starts over from the default selection.
        .onChange(of:transfer.changes,initial:true) {_,changes in selected=changes?.initialSelection ?? []}
        // Cancel and review again waits for the cancellation to settle before reading the files.
        .onChange(of:reviewAgain && job?.phase=="cancelled" && !transfer.working) {_,ready in if ready {startOver()}}
        .popover(isPresented:Binding(get:{previewPath != nil},set:{if !$0 {previewPath=nil;previewText=""}})) {
            VStack(alignment:.leading,spacing:10) {
                Text(previewPath ?? "Captured file").font(.headline)
                ScrollView {Text(previewText).font(.system(size:11,design:.monospaced)).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading)}
            }.padding(18).frame(width:520,height:360)
                .task(id:previewPath) {
                    guard let path=previewPath else{return}
                    do {
                        let text=try await transfer.preview(path)
                        guard !Task.isCancelled,previewPath==path else{return}
                        previewText=text
                    } catch {
                        guard !Task.isCancelled,previewPath==path else{return}
                        previewText=error.localizedDescription
                    }
                }
        }
        .onDisappear{previewPath=nil;previewText=""}
    }
    @ViewBuilder private func phase(_ job:TransferReviewJob)->some View {
        switch job.phase {
        case "review":
            HStack {Button{Task{await transfer.resetReview();back()}}label:{Label("Back",systemImage:"chevron.left")};Spacer();Button("Prepare Cloud"){Task{await transfer.prepare()}}.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(busy || transfer.working)}
        case "uploading":
            ProgressView("Uploading reviewed changes",value:Double(transfer.uploadedBytes),total:Double(job.payloadBytes))
            cancelButton
        case "preparing":
            ProgressView("Preparing the cloud workspace");cancelButton
        case "ready":
            Text("Cloud is ready · Pause the session on this Mac and check its files").font(.caption)
            HStack {cancelButton;Spacer();Button("Pause and check"){Task{await transfer.hold()}}.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(busy || transfer.working)}
        case "holding":
            ProgressView("Checking files on this Mac");cancelButton
        case "confirm":
            if let review = job.transfer?.attachmentReview { TransferAttachmentReviewView(review: review) }
            Label("Paused on this Mac · Files match the review",systemImage:"checkmark").font(.caption)
            if job.input.purpose=="implementation" {
                PermissionFields(provider:local.provider,catalog:catalog,selection:permissions)
                Toggle("Allow this cloud session to use project tools with these permissions",isOn:$approved)
            }
            HStack {cancelButton;Spacer();Button("Move to cloud"){Task{await transfer.confirm(permissions:permissions.wrappedValue,approved:job.input.purpose=="implementation" && approved)}}.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(transfer.working || job.input.purpose=="implementation" && !approved)}
        case "committing":
            ProgressView("Confirming the move to cloud");cancelButton
        case "cancelling":ProgressView("Cancelling the transfer")
        case "blocked":
            if job.needsNewReview==true {
                Button(transfer.cancelling ? "Cancelling…" : "Cancel and review again"){reviewAgain=true;Task{await transfer.cancel()}}
                    .buttonStyle(.borderedProminent).disabled(transfer.cancelling)
            } else {cancelButton}
        case "complete":
            Label("Runs in Cloud",systemImage:"checkmark.circle").foregroundStyle(campGreen)
            HStack {Spacer();Button("Done"){dismiss()}.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)}
        case "cancelled":
            Label("Transfer cancelled · The session stays on this Mac",systemImage:"checkmark")
            Button("Review again",action:startOver).disabled(transfer.working)
        default:EmptyView()
        }
    }
    private var cancelButton:some View {Button(transfer.cancelling ? "Cancelling…" : "Cancel transfer"){Task{await transfer.cancel()}}.disabled(transfer.cancelling)}
    private func capture(_ changes:TransferChanges) {
        guard let input else{return}
        Task {await transfer.capture(local,session:session,input:input,paths:selected.sorted(),history:history,ancestor:changes.remoteBaseCommit,expectedHead:changes.baseCommit)}
    }
    /// Drop the finished review and read the project again, back at file selection.
    private func startOver() {
        reviewAgain=false
        Task {await transfer.resetReview();await transfer.inspect(local,repository:repositoryName,ref:input?.ref ?? "")}
    }
    static func reviewedCount(_ count:Int)->String {
        count==0 ? "No local changes will move" : "\(count) reviewed project \(count==1 ? "change" : "changes")"
    }
    static func noChangesMessage(_ count:Int)->String {
        "No files are selected, so the cloud session starts from your last commit and your \(count) uncommitted \(count==1 ? "change stays" : "changes stay") on this Mac"
    }
}

/// One checkbox for every selectable change. It shows a mixed state while only some are selected.
struct TransferSelectAllToggle: View {
    let paths: [String]
    @Binding var selected: Set<String>
    var body: some View {
        if !paths.isEmpty {
            HStack {
                Toggle(sources:paths.map {path in Binding(get:{selected.contains(path)},set:{if $0 {selected.insert(path)} else {selected.remove(path)}})},isOn:\.self) {
                    Text(Self.label(paths.count))
                }
                Spacer()
                Text("\(selected.count) selected").foregroundStyle(campMuted)
            }.font(.caption)
        }
    }
    static func label(_ count:Int)->String {count==1 ? "1 change" : "All \(count) changes"}
}

struct TransferCommitSummaryView: View {
    let commits: TransferCapture.CommitSummary
    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            Label("\(commits.commits) unpublished \(commits.commits == 1 ? "commit" : "commits")",systemImage:"point.topleft.down.to.point.bottomright.curvepath").font(.caption)
            Text("Git history and authors will be preserved · \(commits.baseCommit.prefix(12)) → \(commits.headCommit.prefix(12))")
                .font(.caption).foregroundStyle(campMuted).textSelection(.enabled)
        }
    }
}
