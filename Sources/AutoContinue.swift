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
