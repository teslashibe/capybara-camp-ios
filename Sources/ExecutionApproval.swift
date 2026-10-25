import SwiftUI

struct ProviderQuestion: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var header: String
    var prompt: String
    var options: [String]
    var multiple: Bool
    var secret: Bool
    var allowText: Bool
}

struct ProviderApprovalDecision: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var label: String
    var allows: Bool
}

struct ProviderApproval: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var kind: String
    var title: String
    var detail: String
    var questions: [ProviderQuestion]
    var canApprove: Bool
    var acceptLabel: String
    var decisions: [ProviderApprovalDecision]? = nil

    var valid: Bool {
        UUID(uuidString: id) != nil && ["command", "file", "permissions", "tool", "question"].contains(kind) &&
        detail.utf8.count <= 65536 && title.utf8.count <= 512 && questions.count <= 8 &&
        Set(questions.map(\.id)).count == questions.count && questions.allSatisfy { $0.options.count <= 16 && $0.prompt.utf8.count <= 8192 } &&
        (decisions ?? []).count <= 16 && Set((decisions ?? []).map(\.id)).count == (decisions ?? []).count &&
        (decisions ?? []).allSatisfy { !$0.id.isEmpty && $0.id.utf8.count <= 200 && !$0.label.isEmpty && $0.label.utf8.count <= 256 }
    }
}

// One plain line of what an approval would allow, read from the raw request.
struct ApprovalSummaryRow: Equatable {
    var label: String
    var value: String
    var code = false
}

extension ProviderApproval {
    /// The command, files, access or tool being approved, in plain rows. Empty
    /// when the request has no shape Camp knows; the raw request still shows.
    var summary: [ApprovalSummaryRow] {
        guard kind != "question", let object = (try? JSONSerialization.jsonObject(with: Data(detail.utf8))) as? [String: Any] else { return [] }
        var rows: [ApprovalSummaryRow] = []
        switch kind {
        case "command":
            if let command = Self.text(object["command"]) { rows.append(.init(label: "Command", value: command, code: true)) }
            if let folder = Self.text(object["cwd"]) { rows.append(.init(label: "Folder", value: folder, code: true)) }
        case "file":
            let changes = (object["changes"] as? [String: Any])?["changes"] as? [[String: Any]] ?? []
            for change in changes.prefix(20) { if let row = Self.fileRow(change) { rows.append(row) } }
            if changes.count > 20 { rows.append(.init(label: "", value: "\(changes.count - 20) more files")) }
            if let root = Self.text(object["grantRoot"]) { rows.append(.init(label: "Write access", value: root + " for the rest of this session")) }
        case "permissions":
            let access = object["permissions"] as? [String: Any] ?? [:]
            if (access["network"] as? [String: Any])?["enabled"] as? Bool == true { rows.append(.init(label: "Network", value: "Allow network access")) }
            let files = access["fileSystem"] as? [String: Any] ?? [:]
            if let read = Self.list(files["read"]) { rows.append(.init(label: "Read", value: read, code: true)) }
            if let write = Self.list(files["write"]) { rows.append(.init(label: "Write", value: write, code: true)) }
        case "tool":
            if let tool = Self.text(object["tool"]) { rows.append(.init(label: "Tool", value: tool)) }
            let input = object["input"] as? [String: Any] ?? [:]
            let known = [("command", "Command", true), ("file_path", "File", true), ("notebook_path", "Notebook", true), ("path", "Folder", true),
                         ("url", "Address", true), ("query", "Search", false), ("pattern", "Pattern", true), ("description", "Description", false)]
            for (key, label, code) in known { if let value = Self.text(input[key]) { rows.append(.init(label: label, value: value, code: code)) } }
            if let old = input["old_string"] as? String, let new = input["new_string"] as? String {
                rows.append(.init(label: "Change", value: "Replaces \(Self.lines(old)) with \(Self.lines(new))"))
            } else if let content = input["content"] as? String { rows.append(.init(label: "Change", value: "Writes \(Self.lines(content))")) }
            else if let edits = input["edits"] as? [Any] { rows.append(.init(label: "Change", value: edits.count == 1 ? "1 edit" : "\(edits.count) edits")) }
            if !known.contains(where: { input[$0.0] != nil }) {
                for key in input.keys.sorted().prefix(4) {
                    guard let value = Self.text(input[key]) else { continue }
                    let name = key.replacingOccurrences(of: "_", with: " ")
                    rows.append(.init(label: name.prefix(1).uppercased() + name.dropFirst(), value: value))
                }
            }
        default: break
        }
        if let reason = Self.text(object["reason"]) { rows.append(.init(label: "Reason", value: reason)) }
        return rows
    }
    private static func text(_ value: Any?) -> String? {
        let raw = (value as? String) ?? (value as? [Any])?.compactMap { $0 as? String }.joined(separator: " ") ?? ""
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed.count > 600 ? String(trimmed.prefix(600)) + "…" : trimmed
    }
    private static func list(_ value: Any?) -> String? {
        let paths = (value as? [Any])?.compactMap { $0 as? String } ?? []
        return paths.isEmpty ? nil : paths.joined(separator: "\n")
    }
    private static func lines(_ text: String) -> String {
        let count = text.isEmpty ? 0 : text.split(separator: "\n", omittingEmptySubsequences: false).count
        return count == 1 ? "1 line" : "\(count) lines"
    }
    // A Codex file change: its path, what happens to it, and lines added and removed.
    private static func fileRow(_ change: [String: Any]) -> ApprovalSummaryRow? {
        guard let path = text(change["path"]) else { return nil }
        let type = (change["kind"] as? [String: Any])?["type"] as? String ?? change["kind"] as? String ?? ""
        let moved = text((change["kind"] as? [String: Any])?["move_path"])
        let label = ["add": "Add", "delete": "Delete"][type] ?? (moved == nil ? "Edit" : "Move")
        let diff = (change["diff"] as? String ?? "").split(separator: "\n", omittingEmptySubsequences: false)
        var counts = ""
        if diff.contains(where: { $0.hasPrefix("@@") }) {
            let added = diff.filter { $0.hasPrefix("+") && !$0.hasPrefix("+++") }.count
            let removed = diff.filter { $0.hasPrefix("-") && !$0.hasPrefix("---") }.count
            counts = " · +\(added) −\(removed)"
        } else if !(change["diff"] as? String ?? "").isEmpty, type == "add" || type == "delete" {
            counts = type == "add" ? " · +\(diff.count)" : " · −\(diff.count)"
        }
        return .init(label: label, value: path + (moved.map { " → " + $0 } ?? "") + counts, code: true)
    }
}

private struct ApprovalContentHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct ConversationApprovalsView: View {
    @ObservedObject var conversation: LocalConversation
    var body: some View {
        if let approval = conversation.approvals.first {
            VStack(alignment: .leading, spacing: 6) {
                if conversation.approvals.count > 1 {
                    Text("\(conversation.approvals.count) requests awaiting review").font(.caption).foregroundStyle(campMuted)
                }
                ProviderApprovalView(approval: approval, sending: conversation.answering.contains(approval.id), answer: { allow, decision, answers in conversation.answer(approval.id, allow: allow, answers: answers, decision: decision) }).id(approval.id)
            }
        }
    }
}

struct ProviderApprovalView: View {
    let approval: ProviderApproval
    var sending: Bool
    var answer: (Bool, String?, [String: [String]]) -> Void
    @State private var selections: [String: Set<String>] = [:]
    @State private var text: [String: String] = [:]
    @State private var showDetails = false
    @State private var contentHeight: CGFloat = 90
    var answers: [String: [String]] {
        Dictionary(uniqueKeysWithValues: approval.questions.map { question in
            let typed = text[question.id, default: ""].trimmingCharacters(in: .whitespacesAndNewlines)
            return (question.id, typed.isEmpty ? question.options.filter { selections[question.id, default: []].contains($0) } : [typed])
        })
    }
    var ready: Bool { approval.questions.allSatisfy { answers[$0.id]?.isEmpty == false } }
    var body: some View {
        let rows = approval.summary
        VStack(alignment: .leading, spacing: 10) {
            Label(approval.title, systemImage: "hand.raised").font(.system(size: 12, weight: .semibold))
            ScrollView {
             VStack(spacing: 0) {
              if approval.kind == "question" {
                VStack(alignment: .leading, spacing: 14) {
                ForEach(approval.questions) { question in
                    VStack(alignment: .leading, spacing: 6) {
                        if !question.header.isEmpty { Text(question.header).font(.system(size: 11, weight: .medium)).foregroundStyle(campMuted) }
                        Text(question.prompt).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
                        ForEach(question.options, id: \.self) { option in
                            Toggle(option, isOn: Binding(get: { selections[question.id, default: []].contains(option) }, set: { selected in
                                if !question.multiple { selections[question.id] = selected ? [option] : [] }
                                else if selected { selections[question.id, default: []].insert(option) }
                                else { selections[question.id]?.remove(option) }
                                text[question.id] = ""
                            })).toggleStyle(.checkbox).font(.system(size: 11))
                        }
                        if question.allowText || question.options.isEmpty {
                            if question.secret { SecureField("Your answer", text: Binding(get: { text[question.id, default: ""] }, set: { text[question.id] = $0 })) }
                            else { TextField("Your answer", text: Binding(get: { text[question.id, default: ""] }, set: { text[question.id] = $0 })) }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                }.frame(maxWidth: .infinity, alignment: .leading)
              } else if !rows.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(row.label).font(.system(size: 11)).foregroundStyle(campMuted).frame(width: 82, alignment: .leading)
                            Text(row.value).font(.system(size: 12, design: row.code ? .monospaced : .default)).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    DisclosureGroup("Details", isExpanded: $showDetails) {
                        Text(approval.detail).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.font(.system(size: 11)).accessibilityHint("Shows the full request from the provider")
                }.frame(maxWidth: .infinity, alignment: .leading)
              } else {
                Text(approval.detail).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
              }
             }.background(GeometryReader { content in Color.clear.preference(key: ApprovalContentHeight.self, value: content.size.height) })
            }
            // Grow with the request up to 240pt, then scroll.
            .frame(height: min(max(contentHeight, 40), 240))
            .onPreferenceChange(ApprovalContentHeight.self) { contentHeight = $0 }
            HStack {
                if !approval.canApprove { Text("The full action is unavailable for review").font(.caption).foregroundStyle(campMuted) }
                Spacer()
                if let decisions = approval.decisions, !decisions.isEmpty {
                    ForEach(decisions.filter { !$0.allows }) { decision in
                        Button(decision.label) { answer(false, decision.id, [:]) }
                    }
                    let allowed = decisions.filter(\.allows)
                    if allowed.count == 1, let decision = allowed.first {
                        Button(sending ? "Sending…" : decision.label) { answer(true, decision.id, [:]) }
                            .buttonStyle(.borderedProminent).tint(campGreen).disabled(!approval.canApprove)
                    } else if !allowed.isEmpty {
                        Menu(sending ? "Sending…" : "Allow…") {
                            ForEach(allowed) { decision in Button(decision.label) { answer(true, decision.id, [:]) } }
                        }.disabled(!approval.canApprove)
                    }
                } else {
                    Button(approval.kind == "question" ? "Cancel" : "Decline") { answer(false, nil, [:]) }
                    Button(sending ? "Sending…" : approval.acceptLabel) { answer(true, nil, answers) }
                        .buttonStyle(.borderedProminent).tint(campGreen).disabled(!approval.canApprove || !ready)
                }
            }.disabled(sending).fixedSize(horizontal: false, vertical: true)
        }.padding(12).background(campGreen.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 9))
    }
}
