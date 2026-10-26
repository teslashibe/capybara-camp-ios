import Foundation

@main struct ExecutionApprovalTests {
    @MainActor static func until(_ condition: () -> Bool) async throws {
        for _ in 0..<1000 { if condition() { return }; try await Task.sleep(for: .milliseconds(10)) }
        preconditionFailure("Execution approval test timed out")
    }
    static func approval(_ kind: String, _ detail: [String: Any]) throws -> ProviderApproval {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: detail, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self)
        return ProviderApproval(id: UUID().uuidString, kind: kind, title: "Approve", detail: json, questions: [], canApprove: true, acceptLabel: "Allow once")
    }
    @MainActor static func main() async throws {
        // Approval cards lead with what would happen, not the provider's raw request.
        let command = try approval("command", ["threadId": "t", "turnId": "u", "itemId": "i", "command": "npm test", "cwd": "/repo", "reason": "Run the tests"])
        precondition(command.summary == [ApprovalSummaryRow(label: "Command", value: "npm test", code: true),
            ApprovalSummaryRow(label: "Folder", value: "/repo", code: true), ApprovalSummaryRow(label: "Reason", value: "Run the tests")])
        let files = try approval("file", ["threadId": "t", "itemId": "i", "changes": ["id": "i", "type": "fileChange", "changes": [
            ["path": "/repo/App.swift", "kind": ["type": "update"], "diff": "@@ -1,2 +1,3 @@\n-old\n+new\n+more\n same"],
            ["path": "/repo/New.swift", "kind": ["type": "add"], "diff": "one\ntwo"],
            ["path": "/repo/Old.swift", "kind": ["type": "update", "move_path": "/repo/Moved.swift"], "diff": ""]]]])
        precondition(files.summary.map(\.label) == ["Edit", "Add", "Move"])
        precondition(files.summary[0].value == "/repo/App.swift · +2 −1" && files.summary[1].value == "/repo/New.swift · +2" && files.summary[2].value == "/repo/Old.swift → /repo/Moved.swift")
        let access = try approval("permissions", ["permissions": ["network": ["enabled": true], "fileSystem": ["write": ["/repo", "/tmp"]]]])
        precondition(access.summary == [ApprovalSummaryRow(label: "Network", value: "Allow network access"), ApprovalSummaryRow(label: "Write", value: "/repo\n/tmp", code: true)])
        let edit = try approval("tool", ["tool": "Edit", "input": ["file_path": "/repo/a.txt", "old_string": "a", "new_string": "b\nc"], "reason": NSNull()])
        precondition(edit.summary == [ApprovalSummaryRow(label: "Tool", value: "Edit"), ApprovalSummaryRow(label: "File", value: "/repo/a.txt", code: true),
            ApprovalSummaryRow(label: "Change", value: "Replaces 1 line with 2 lines")])
        let other = try approval("tool", ["tool": "mcp__fixture", "input": ["max_results": "5"]])
        precondition(other.summary.last == ApprovalSummaryRow(label: "Max results", value: "5"))
        precondition(ProviderApproval(id: UUID().uuidString, kind: "command", title: "Run", detail: "echo fixture", questions: [], canApprove: true, acceptLabel: "Allow").summary.isEmpty,
                     "An unreadable request must fall back to the raw text")
        let source = CampSession(id: "local", sessionID: UUID().uuidString, provider: "Codex", sourceID: "fixture", sourceLabel: "Fixture", root: "/tmp", title: "Approval fixture", cwd: "/tmp", updated: 1, path: "", accountID: "", archived: false)
        let blocked = LocalConversation(session: source, history: [], prompt: "implement")
        var built = false
        do { try blocked.start(prompt: "implement", model: "", tuning: ModelTuning(), mode: .implementation, makeProcess: { built = true; return fixtureProcess("complete") }); preconditionFailure("Unapproved implementation started") } catch {}
        precondition(!built)

        let id = UUID().uuidString, providerID = UUID().uuidString
        let run = LocalConversation(session: source, history: [], prompt: "implement")
        var result: ConversationResult?, created: String?
        run.completed = { result = $0 }; run.sessionCreated = { created = $0 }
        try run.start(prompt: "implement", model: "fixture", tuning: ModelTuning(), mode: .implementation, executionApproved: true, newSession: true, executionContext: String(repeating: "a", count: 64), makeProcess: {
            fixtureProcess("question-approval", [providerID, id])
        })
        try await until { run.approvals.count == 1 }
        precondition(created == providerID && run.providerSessionID == providerID)
        run.answer("unknown", allow: true)
        precondition(run.answering.isEmpty)
        run.answer(id, allow: true)
        try await until { run.notice == "Answer the question" && run.answering.isEmpty }
        precondition(run.approvals.count == 1)
        run.answer(id, allow: true, answers: ["answer": ["line 1\nline 2"]])
        try await until { result != nil }
        precondition(result?.state == "completed" && run.approvals.isEmpty && run.answering.isEmpty)

        result = nil
        let cancelled = LocalConversation(session: source, history: [], prompt: "cancel")
        cancelled.completed = { result = $0 }
        try cancelled.start(prompt: "cancel", model: "", tuning: ModelTuning(), mode: .implementation, executionApproved: true, executionContext: String(repeating: "a", count: 64), makeProcess: {
            fixtureProcess("command-approval", [id])
        })
        try await until { cancelled.approvals.count == 1 }
        cancelled.stop(); cancelled.answer(id, allow: true)
        precondition(cancelled.approvals.isEmpty && cancelled.answering.isEmpty)
        try await until { result != nil }
        precondition(result?.state == "cancelled")

        result = nil
        let chat = LocalConversation(session: source, history: [], prompt: "read only")
        chat.completed = { result = $0 }
        try chat.start(prompt: "read only", model: "", tuning: ModelTuning(), makeProcess: {
            fixtureProcess("unexpected-approval", [id])
        })
        try await until { result != nil }
        precondition(result?.state == "uncertain" && chat.approvals.isEmpty)
        precondition(Bridge.activeProcesses.isEmpty)
        print("PASS: implementation approval gate, session identity, question replies, stale requests, rejection recovery and cancellation")
    }
}
