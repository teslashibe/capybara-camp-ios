import SwiftUI
import UniformTypeIdentifiers

// Manage sources → Accounts: the auto-continue switch and one ordered list of
// local subscription profiles per provider, with each account and its usage.
struct AutoContinueAccountsView: View {
    @ObservedObject var store: CampStore
    @ObservedObject var accounts: AutoContinue
    @State private var dragged: String?
    init(store: CampStore) { self.store = store; self.accounts = store.autoContinue }
    static let dragPrefix = "capybara-camp-account:"

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle("Keep going on another account when one hits its limit", isOn: Binding(get: { accounts.enabled }, set: { accounts.setEnabled($0) }))
                .toggleStyle(.switch).font(.system(size: 13, weight: .medium))
            Text("Camp moves the session to the next account in the list and continues the work there. Model provider profiles don't take part")
                .font(.system(size: 12)).foregroundStyle(campMuted).fixedSize(horizontal: false, vertical: true)
            ForEach(["Codex", "Claude"], id: \.self) { provider in
                let rows = accounts.ordered(provider, store.sources)
                if !rows.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 7) { ProviderMark(provider: provider, size: 14); Text(provider).font(.system(size: 12, weight: .semibold)) }
                        ForEach(Array(rows.enumerated()), id: \.element.id) { index, source in
                            row(source, index: index, rows: rows)
                        }
                    }.opacity(accounts.enabled ? 1 : 0.6)
                }
            }
            if store.sources.allSatisfy({ $0.backend != nil }) {
                Text("Add a local Codex or Claude profile to choose accounts").font(.system(size: 12)).foregroundStyle(campMuted)
            }
            HStack(spacing: 8) {
                if accounts.checking { ProgressView().controlSize(.small); Text("Checking accounts…") }
                else if let checked = accounts.checkedAt { Text("Checked \(checked.formatted(date: .omitted, time: .shortened))") }
                Spacer()
                Button("Check again") { Task { await accounts.refresh(store.sources); store.resumeAfterReset() } }.disabled(accounts.checking)
            }.font(.system(size: 11)).foregroundStyle(campMuted)
            if !accounts.error.isEmpty { CampErrorText(accounts.error, size: 12) }
        }
        .task { if accounts.stale { await accounts.refresh(store.sources); store.resumeAfterReset() } }
    }

    private func row(_ source: CampSource, index: Int, rows: [CampSource]) -> some View {
        let usage = accounts.usage[source.id]
        let takesPart = accounts.participates(source) || !accounts.included(source.id)
        return HStack(alignment: .top, spacing: 10) {
            Image(systemName: "line.3.horizontal").foregroundStyle(campMuted).padding(.top, 2).accessibilityHidden(true)
                .help("Drag to change the order")
            VStack(alignment: .leading, spacing: 5) {
                Text(source.label).font(.system(size: 13, weight: .medium))
                Text(Self.identity(usage)).font(.system(size: 11)).foregroundStyle(campMuted).textSelection(.enabled)
                if let first = sameAccount(source, rows: rows) {
                    Label("Same account as \(first.label) · Skipped when that account is at its limit", systemImage: "link").font(.system(size: 11)).foregroundStyle(campMuted)
                }
                if let block = accounts.block(source.id, sources: store.sources) {
                    CampErrorText(Self.blockText(block, now: accounts.clock()), size: 11)
                }
                ForEach(Array(meters(source).enumerated()), id: \.offset) { _, window in meter(window) }
                if usage?.usageSource == "transcript" { Text("From the last limit in its history").font(.system(size: 10)).foregroundStyle(campMuted) }
                if let error = usage?.error { CampErrorText(error, size: 11) }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 6) {
                Toggle("Use for auto-continue", isOn: Binding(get: { accounts.included(source.id) }, set: { accounts.setIncluded(source.id, $0) }))
                    .toggleStyle(.switch).controlSize(.mini).labelsHidden().disabled(!takesPart)
                    .help(takesPart ? "Use \(source.label) for auto-continue" : "Only signed-in subscription accounts take part")
                    .accessibilityLabel("Use \(source.label) for auto-continue")
                HStack(spacing: 0) {
                    CampPlainButton { accounts.reorder(source.id, to: index - 1, provider: source.provider, sources: store.sources) } label: { CampIconLabel(symbol: "chevron.up") }
                        .disabled(index == 0).help("Move up").accessibilityLabel("Move \(source.label) up")
                    CampPlainButton { accounts.reorder(source.id, to: index + 1, provider: source.provider, sources: store.sources) } label: { CampIconLabel(symbol: "chevron.down") }
                        .disabled(index == rows.count - 1).help("Move down").accessibilityLabel("Move \(source.label) down")
                }.foregroundStyle(campMuted)
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(dragged == source.id ? 0.4 : 0.75)).clipShape(RoundedRectangle(cornerRadius: 10))
        .onDrag {
            dragged = source.id
            return NSItemProvider(object: (Self.dragPrefix + source.id) as NSString)
        }
        .onDrop(of: [.plainText], delegate: AccountRowDrop(accounts: accounts, store: store, target: source, index: index, dragged: $dragged))
    }

    // Profiles after the first one on an account say which one they share it with.
    private func sameAccount(_ source: CampSource, rows: [CampSource]) -> CampSource? {
        guard let key = accounts.usage[source.id]?.accountKey else { return nil }
        let first = rows.first { accounts.usage[$0.id]?.accountKey == key }
        return first?.id == source.id ? nil : first
    }
    // What this Mac last saw: live meters from Camp's own turns, else the check.
    private func meters(_ source: CampSource) -> [UsageWindow] {
        let checked = accounts.usage[source.id]
        if let live = accounts.meters[source.id], live.at >= (checked?.checkedAt ?? 0) { return live.meter.windows }
        return checked?.windows ?? []
    }
    private func meter(_ window: UsageWindow) -> some View {
        let used = Int(window.usedPercent.rounded())
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("\(Self.windowName(window)) · \(used)% used")
                Spacer()
                if let reset = window.resetsAt { Text("Resets \(AutoContinue.resetText(reset, now: accounts.clock()))") }
            }.font(.system(size: 10)).foregroundStyle(campMuted)
            ProgressView(value: min(max(window.usedPercent, 0), 100), total: 100).progressViewStyle(.linear)
                .tint(window.usedPercent >= 100 ? campWarning : campGreen).controlSize(.mini)
                .accessibilityLabel(Self.windowName(window)).accessibilityValue("\(used)% used")
        }.frame(maxWidth: 320)
    }

    static func windowName(_ window: UsageWindow) -> String {
        switch window.kind {
        case "session": return "Session"
        case "weekly": return "Weekly"
        case "model": return window.name.map { "\($0) weekly" } ?? "Model"
        default: return "Usage"
        }
    }
    static func identity(_ usage: ProfileUsage?) -> String {
        guard let usage, usage.checkedAt > 0 else { return usage?.error == nil ? "Not checked yet" : "Account unknown" }
        guard usage.signedIn else { return "Signed out" }
        guard usage.subscription else { return "Uses an API key · Doesn't take part" }
        return [usage.email, usage.plan.map(campStateLabel)].compactMap { $0 }.joined(separator: " · ").nonEmpty ?? "Signed in"
    }
    static func blockText(_ block: AccountBlock, now: Date) -> String {
        guard let reset = block.resetsAt else { return "At its limit" }
        return "At its limit until \(AutoContinue.resetText(reset, now: now))"
    }
}

private extension String { var nonEmpty: String? { isEmpty ? nil : self } }

// Dropping a profile on another row puts it in that row's place.
struct AccountRowDrop: DropDelegate {
    let accounts: AutoContinue
    let store: CampStore
    let target: CampSource
    let index: Int
    @Binding var dragged: String?
    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.plainText]) }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool {
        dragged = nil
        guard let provider = info.itemProviders(for: [.plainText]).first else { return false }
        _ = provider.loadObject(ofClass: NSString.self) { [accounts, store, target, index] value, _ in
            guard let payload = value as? String, payload.hasPrefix(AutoContinueAccountsView.dragPrefix) else { return }
            let id = String(payload.dropFirst(AutoContinueAccountsView.dragPrefix.count))
            Task { @MainActor in
                guard id != target.id, store.sources.contains(where: { $0.id == id && $0.provider == target.provider }) else { return }
                accounts.reorder(id, to: index, provider: target.provider, sources: store.sources)
            }
        }
        return true
    }
}
