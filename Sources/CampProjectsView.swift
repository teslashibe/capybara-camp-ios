import SwiftUI

struct ProjectAssignmentMenu: View {
    @ObservedObject var store: CampStore
    let session: CampSession
    var body: some View {
        Menu {
            Button("Inbox") { store.assignProject(session,to:nil) }
            let values=store.sharedProjectSession(session) != nil ? store.cloud.projects : store.projects.projects
            ForEach(values.filter { !$0.isArchived && !$0.isInbox }) { project in
                Button { store.assignProject(session,to:project.id) } label: {
                    if store.assignedProject(session)?.id==project.id { Label(project.name,systemImage:"checkmark") } else { Text(project.name) }
                }
            }
            Divider()
            Button("Manage projects") { store.projectSheet=true }
        } label: { Label(store.projectLabel(session),systemImage:"folder").lineLimit(1) }
            .disabled(store.sharedProjectSession(session) != nil && !store.canManageSharedProjects)
            .accessibilityLabel("Project for "+session.title)
    }
}

struct ProjectSidebar: View {
    @ObservedObject var store: CampStore
    @ObservedObject var local: LocalProjects
    @ObservedObject var cloud: CampConnection
    @State private var allLocal = false
    @State private var allCloud = false
    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            HStack {
                Text("PROJECTS").font(.system(size:10,weight:.semibold)).tracking(1.4).foregroundStyle(campMuted)
                Spacer()
                Button { store.projectSheet=true } label: { CampIconLabel(symbol: "plus") }.buttonStyle(.plain).help("Manage projects").accessibilityLabel("Manage projects")
            }
            entry("All projects",key:"all",icon:"square.stack")
            entry("Inbox",key:"inbox",icon:"tray")
            ForEach(Self.shown(local.projects,prefix:"local:",selected:store.projectFilter,all:allLocal)) { project in entry(project.name+(project.isArchived ? " · Archived":""),key:"local:"+project.id,icon:project.isArchived ? "archivebox":"folder") }
            showAll(local.projects,expanded:$allLocal)
            ForEach(Self.shown(cloud.projects,prefix:"cloud:",selected:store.projectFilter,all:allCloud)) { project in entry(project.name+(project.isArchived ? " · Archived":""),key:"cloud:"+project.id,icon:project.isArchived ? "archivebox":"person.2") }
            showAll(cloud.projects,expanded:$allCloud)
        }
    }
    // The first three active projects per scope, all of them once expanded,
    // plus the selected one so a chosen filter never disappears.
    static func shown(_ projects:[CampProject],prefix:String,selected:String,all:Bool)->[CampProject] {
        let active=projects.filter { !$0.isArchived && !$0.isInbox }
        var result=all ? active : Array(active.prefix(3))
        if let current=projects.first(where:{prefix+$0.id==selected}),!result.contains(where:{$0.id==current.id}) { result.append(current) }
        return result
    }
    @ViewBuilder private func showAll(_ projects:[CampProject],expanded:Binding<Bool>) -> some View {
        let count=projects.filter { !$0.isArchived && !$0.isInbox }.count
        if count > 3 {
            CampPlainButton { expanded.wrappedValue.toggle() } label: { Text(expanded.wrappedValue ? "Show fewer" : "Show all (\(count))") }
                .font(.system(size: 11)).foregroundStyle(campGreen).padding(.leading, 6).frame(minHeight: 24)
        }
    }
    private func entry(_ title:String,key:String,icon:String) -> some View {
        Button { store.showBoard(project: key) } label: {
            Label(title,systemImage:icon).font(.system(size:11)).lineLimit(1).frame(maxWidth:.infinity,alignment:.leading).padding(6)
                .background(store.projectFilter==key ? campGreen.opacity(0.1):.clear).clipShape(RoundedRectangle(cornerRadius:6))
                .contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

struct CampProjectsView: View {
    @ObservedObject var store: CampStore
    @ObservedObject var local: LocalProjects
    @ObservedObject var cloud: CampConnection
    @Environment(\.dismiss) private var dismiss
    @State private var shared=false
    @State private var selected:String?
    @State private var name=""
    @State private var repositories=""
    @State private var archived=false
    @State private var showArchived=false
    @State private var error=""
    @State private var working=false
    var values:[CampProject] { shared ? cloud.projects : local.projects }
    var project:CampProject? { values.first { $0.id==selected } }
    var pending:[CloudOutboxItem] { cloud.pending.filter { $0.path.contains("/projects") || $0.path.hasSuffix("/project") } }
    var body:some View {
        VStack(alignment:.leading,spacing:16) {
            HStack { Text("Projects").font(.title2);Spacer();Button { dismiss() } label: { Image(systemName:"xmark").frame(width:28,height:28) }.buttonStyle(.plain).help("Close").accessibilityLabel("Close projects").keyboardShortcut(Self.editing(project,name:name,repositories:repositories,archived:archived) ? nil : KeyboardShortcut.cancelAction) }
            Text("Group client work across repositories, plans and sessions").font(.system(size:12)).foregroundStyle(campMuted)
            CampSegmentedControl(options: [(false, "On this Mac"), (true, "Shared Camp")], selection: $shared).frame(width: 260).disabled(cloud.scope==nil)
                .onChange(of:shared) { _,_ in reset() }
            HStack(alignment:.top,spacing:20) {
                VStack(alignment:.leading,spacing:8) {
                    Button("New project",systemImage:"plus") { reset() }.disabled(working)
                    Toggle("Show archived",isOn:$showArchived).toggleStyle(.checkbox).font(.caption)
                    ScrollView {
                        VStack(spacing:3) {
                            ForEach(values.filter { showArchived || !$0.isArchived }) { value in
                                Button { select(value) } label: {
                                    Label(value.name+(value.isArchived ? " · Archived":""),systemImage:value.isInbox ? "tray":"folder")
                                        .frame(maxWidth:.infinity,alignment:.leading).padding(8).background(selected==value.id ? campGreen.opacity(0.12):.clear).clipShape(RoundedRectangle(cornerRadius:6))
                                }.buttonStyle(.plain)
                            }
                        }
                    }.frame(width:200,height:270)
                }
                VStack(alignment:.leading,spacing:10) {
                    CampProjectFields(name:$name,repositories:$repositories)
                    if project != nil { Toggle("Archived",isOn:$archived).toggleStyle(.checkbox) }
                    HStack {
                        if let project { Button("Show tickets") { store.projectFilter=(shared ? "cloud:":"local:")+project.id;dismiss() } }
                        Spacer()
                        Button(selected==nil ? "Create project":"Save project") { save() }.buttonStyle(.borderedProminent).tint(campGreen)
                    }
                }.disabled(working || project?.isInbox==true || (shared && !store.canManageSharedProjects))
            }
            if !error.isEmpty { CampErrorText(error, size: 11) }
            else if !shared && !local.error.isEmpty { CampErrorText(local.error, size: 11) }
            if shared && !pending.isEmpty {
                Divider()
                ForEach(Array(pending.prefix(8))) { item in
                    HStack {
                        Label(["failed","conflict"].contains(item.state) ? "Project change needs review · "+item.problem : "Project change waiting to sync",systemImage:item.state=="conflict" ? "exclamationmark.circle":"clock")
                        Spacer()
                        if ["failed","conflict"].contains(item.state) { Button("Discard") { Task { await cloud.discardProjectChange(item) } } }
                    }.font(.caption)
                }
                Text("Conflicting changes stay pending for review. Reopen the latest project or ticket, then choose the change again.").font(.caption).foregroundStyle(campMuted)
            }
        }.padding(24).frame(width:720).background(campCream)
    }
    // Escape reaches the close button even from inside the links editor, so it
    // only closes the sheet while nothing typed would be lost.
    static func editing(_ project:CampProject?,name:String,repositories:String,archived:Bool)->Bool {
        guard let project else { return !name.isEmpty || !repositories.isEmpty }
        return name != project.name || repositories != project.repositoryURLs.joined(separator:"\n") || archived != project.isArchived
    }
    private func reset() { selected=nil;name="";repositories="";archived=false;error="" }
    private func select(_ value:CampProject) { selected=value.id;name=value.name;repositories=value.repositoryURLs.joined(separator:"\n");archived=value.isArchived;error="" }
    private func save() {
        working=true
        let current=project
        let urls=repositories.split(whereSeparator:\.isNewline).map(String.init)
        Task {
            defer { working=false }
            do {
                if shared { try await cloud.queueProjectSave(current,name:name,repositories:urls,archived:archived);reset() }
                else {
                    let value=CampProject(id:current?.id ?? UUID().uuidString,name:name,revision:current?.version,archived:archived,repositories:urls)
                    try await local.save(value,expectedRevision:current?.version ?? 0)
                    if let saved=local.projects.first(where:{$0.id==value.id}) { select(saved) }
                }
            } catch { self.error=error.localizedDescription }
        }
    }
}

struct CampProjectFields: View {
    @Binding var name: String
    @Binding var repositories: String
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Project name", text: $name).textFieldStyle(.roundedBorder).accessibilityLabel("Project name")
            Text("Repository links").font(.system(size: 12, weight: .medium))
            TextEditor(text: $repositories).font(.system(size: 12, design: .monospaced)).frame(height: 115).padding(6).background(.white).clipShape(RoundedRectangle(cornerRadius: 7)).accessibilityLabel("Repository links")
            Text("Optional GitHub URLs, one per line. Linking organizes work; Git access is connected separately.").font(.system(size: 11)).foregroundStyle(campMuted)
        }
    }
}
