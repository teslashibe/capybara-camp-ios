import SwiftUI
import AppKit

func abbreviatedHome(_ path: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
}

extension CampStore {
    func showModelProviders(profile: String? = nil, replaceKey: Bool = false) {
        if let profile { modelProviders.selectedID = profile }
        if replaceKey, let profile { modelProviders.replacingKey = profile; modelProviders.choosingModels = "" }
        sourceTab = "Models"
        // A sheet can't present another while it is still dismissing.
        guard newSessionSheet != nil else { sourceSheet = true; return }
        newSessionSheet = nil
        Task { try? await Task.sleep(for: .milliseconds(350)); sourceSheet = true }
    }
    // The composer footer names what pays for a turn.
    func credentialSummary(_ s: CampSession) -> String {
        s.backend == nil ? "Uses \(s.sourceLabel) login" : "Uses your \(s.sourceLabel) API key"
    }
    func showMissingKey(_ missing: ModelProviderKeyMissing) {
        banner = missing.localizedDescription
        bannerAction = CampBannerAction(message: banner, title: "Open Model providers") { [weak self] in
            self?.banner = ""
            self?.showModelProviders(profile: missing.profile, replaceKey: true)
        }
    }
}

struct ModelProvidersView: View {
    @ObservedObject var store: CampStore
    @ObservedObject var providers: ModelProviders
    @State private var preset = "venice"
    @State private var name = ""
    @State private var baseURL = ""
    @State private var headers = ""
    @State private var model = ""
    @State private var key = ""
    @State private var replacement = ""
    @State private var removing: ProviderProfile?

    init(store: CampStore) { self.store = store; self.providers = store.modelProviders }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Model providers").font(.headline)
            Text("Run Codex with models from Venice AI, OpenRouter, Hugging Face or an endpoint you host. Each provider gets its own profile in the sidebar.")
                .font(.system(size: 12)).foregroundStyle(campMuted).fixedSize(horizontal: false, vertical: true)
            ForEach(providers.profiles) { profile in card(profile) }
            if providers.adding || providers.profiles.isEmpty { addForm }
            if !providers.working.isEmpty {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text(providers.working) }.font(.system(size: 12)).foregroundStyle(campMuted)
            }
            if !providers.error.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Label(providers.error, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    if !providers.detail.isEmpty { Text(providers.detail).foregroundStyle(campMuted).padding(.leading, 22) }
                }.font(.system(size: 12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            } else if !providers.notice.isEmpty {
                Label(providers.notice, systemImage: "checkmark.circle").font(.system(size: 12)).foregroundStyle(campGreen)
            }
        }.textFieldStyle(.roundedBorder)
            .task { await providers.refresh() }
            .confirmationDialog("Remove \(removing?.name ?? "this provider")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
                if let profile = removing {
                    Button("Remove \(profile.name)", role: .destructive) { Task { await providers.remove(profile) }; removing = nil }
                }
                Button("Cancel", role: .cancel) { removing = nil }
            } message: {
                Text("Camp deletes the key from the Keychain. The sessions stay in \(removing.map { abbreviatedHome($0.profile) } ?? "the profile folder") and show as an ordinary Codex profile.")
            }
    }

    private func card(_ profile: ProviderProfile) -> some View {
        let selected = providers.selectedID == profile.profile
        return VStack(alignment: .leading, spacing: 12) {
            Button {
                providers.selectedID = selected ? "" : profile.profile
                providers.replacingKey = ""; providers.choosingModels = ""; replacement = ""
            } label: {
                HStack(alignment: .top, spacing: 9) {
                    ProviderMark(provider: "Codex", size: 18)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(profile.name).font(.system(size: 13, weight: .medium))
                        Text(profile.name == profile.providerName ? ModelProviders.count(profile.models.count) : "\(profile.providerName) · \(ModelProviders.count(profile.models.count))").font(.system(size: 11)).foregroundStyle(campMuted)
                    }
                    Spacer()
                    keyStatus(profile)
                    Image(systemName: selected ? "chevron.up" : "chevron.down").font(.system(size: 9)).foregroundStyle(campMuted).padding(.top, 3)
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityLabel("\(profile.name), \(profile.providerName)").accessibilityValue(selected ? "Expanded" : "Collapsed")
            if selected { details(profile) }
        }.padding(13).frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(selected ? 0.9 : 0.7)).clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func keyStatus(_ profile: ProviderProfile) -> some View {
        let saved = providers.hasKey(profile)
        return Label(saved ? "Key saved" : profile.keyRequired ? "Add a key" : "No key", systemImage: saved ? "checkmark.circle" : "key")
            .font(.system(size: 11)).foregroundStyle(saved || !profile.keyRequired ? campMuted : Color.orange)
    }

    private func details(_ profile: ProviderProfile) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            info("Endpoint", profile.baseURL, monospaced: true)
            info("Folder", abbreviatedHome(profile.profile), monospaced: true)
            info("Default model", profile.models.first?.label ?? "None chosen")
            if !profile.models.isEmpty { info("Models", profile.models.map(\.label).joined(separator: ", ")) }
            if let updated = ISO8601DateFormatter().date(from: profile.modelsUpdatedAt) {
                info("Models updated", updated.formatted(.relative(presentation: .named)))
            }
            HStack(spacing: 8) {
                Button("Choose models") {
                    providers.replacingKey = ""; providers.choosingModels = profile.profile
                    Task { await providers.loadCandidates(profile) }
                }
                Button("Refresh models") { Task { await providers.refreshModels(profile) } }
                Button(providers.hasKey(profile) ? "Replace key" : "Add key") { providers.choosingModels = ""; providers.replacingKey = profile.profile; replacement = "" }
                Spacer()
                if let source = store.sources.first(where: { $0.id == profile.sourceID }) {
                    Button("New session") { store.sourceSheet = false; Task { try? await Task.sleep(for: .milliseconds(350)); store.newSession(source.id) } }
                }
                Button("Remove", role: .destructive) { removing = profile }
            }.font(.system(size: 12)).disabled(!providers.working.isEmpty)
            if providers.replacingKey == profile.profile { keyForm(profile) }
            if providers.choosingModels == profile.profile, let candidates = providers.candidates[profile.profile] {
                ProviderModelChooser(profile: profile, candidates: candidates, busy: !providers.working.isEmpty,
                    save: { ids in Task { await providers.saveModels(profile, ids: ids) } },
                    cancel: { providers.choosingModels = "" }).id(profile.profile + ":" + profile.modelsUpdatedAt)
            }
        }
    }

    private func info(_ label: String, _ value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).frame(width: 100, alignment: .leading).foregroundStyle(campMuted)
            Text(value).font(.system(size: 11, design: monospaced ? .monospaced : .default)).lineLimit(3).textSelection(.enabled)
        }.font(.system(size: 11))
    }

    private func keyForm(_ profile: ProviderProfile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            CampSettingsField("API key for \(profile.name)") {
                SecureField(profile.keyRequired ? "Paste the new key" : "Optional for an endpoint on this Mac", text: $replacement)
                    .accessibilityLabel("API key for \(profile.name)").onSubmit { replaceKey(profile) }
            }
            Text("Camp checks the key with one short request before saving it").font(.system(size: 11)).foregroundStyle(campMuted)
            HStack {
                Spacer()
                Button("Cancel") { providers.replacingKey = ""; replacement = "" }
                Button("Check and save key") { replaceKey(profile) }.buttonStyle(.borderedProminent).tint(campGreen)
                    .disabled(replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !providers.working.isEmpty)
            }.font(.system(size: 12))
        }.padding(12).background(campGreen.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 9))
    }

    private func replaceKey(_ profile: ProviderProfile) {
        let value = replacement
        Task { if await providers.replaceKey(profile, key: value) { replacement = "" } }
    }

    private var current: ModelProviderPreset { ModelProviderPreset.named(preset) ?? ModelProviderPreset.all[0] }
    private var addForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add a provider").font(.system(size: 13, weight: .medium))
            CampSegmentedControl(options: ModelProviderPreset.all.map { ($0.id, $0.shortName) }, selection: $preset).accessibilityLabel("Provider")
            CampSettingsField("Name") { TextField(current.name, text: $name).accessibilityLabel("Profile name") }
            if preset == "custom" {
                CampSettingsField("Base URL") { TextField("https://example.com/v1", text: $baseURL).accessibilityLabel("Base URL") }
                CampSettingsField("Headers") {
                    TextField("Optional · One Name: value per line", text: $headers, axis: .vertical).lineLimit(1...4).accessibilityLabel("Headers")
                }
                CampSettingsField("Model ID") { TextField("Needed when the endpoint doesn't list its models", text: $model).accessibilityLabel("Model ID") }
            }
            CampSettingsField("API key") {
                SecureField(preset == "custom" ? "Optional for an endpoint on this Mac" : "Paste your key", text: $key).accessibilityLabel("API key").onSubmit { add() }
            }
            Text(preset == "custom" ? "Camp checks the endpoint with one short request. Use HTTPS, or plain HTTP only for an endpoint on this Mac, and put the key in the key field, not a header." : current.keyHint + ". Camp checks it with one short request, then keeps it in this Mac's Keychain.")
                .font(.system(size: 11)).foregroundStyle(campMuted).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                if !providers.profiles.isEmpty { Button("Cancel") { providers.adding = false; key = "" } }
                Button("Check and save") { add() }.buttonStyle(.borderedProminent).tint(campGreen)
                    .disabled(!providers.working.isEmpty || (preset != "custom" && key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) || (preset == "custom" && baseURL.trimmingCharacters(in: .whitespaces).isEmpty))
            }.font(.system(size: 12))
        }.padding(14).background(.white.opacity(0.7)).clipShape(RoundedRectangle(cornerRadius: 10))
            .onChange(of: preset) { _, _ in providers.error = ""; providers.detail = "" }
    }

    private func add() {
        let parsed: [String: String]
        do { parsed = preset == "custom" ? try ModelProviders.headers(headers) : [:] }
        catch { providers.error = error.localizedDescription; providers.detail = ""; return }
        let value = key
        Task {
            guard await providers.add(preset: preset, name: name, baseURL: baseURL, headers: parsed, model: preset == "custom" ? model : "", key: value) != nil else { return }
            name = ""; baseURL = ""; headers = ""; model = ""; key = ""
        }
    }

}

// The helper lists up to 40 tool-capable models, coding models first. The
// first chosen model is the profile's default.
struct ProviderModelChooser: View {
    let profile: ProviderProfile
    let candidates: [ProviderModel]
    let busy: Bool
    let save: ([String]) -> Void
    let cancel: () -> Void
    @State private var chosen: [String]
    @State private var defaultModel: String
    @State private var query = ""
    @State private var typed = ""

    init(profile: ProviderProfile, candidates: [ProviderModel], busy: Bool, save: @escaping ([String]) -> Void, cancel: @escaping () -> Void) {
        self.profile = profile; self.candidates = candidates; self.busy = busy; self.save = save; self.cancel = cancel
        let saved = profile.models.map(\.id)
        _chosen = State(initialValue: saved.isEmpty ? ModelProviders.recommended(candidates) : saved)
        _defaultModel = State(initialValue: saved.first ?? ModelProviders.recommended(candidates).first ?? "")
    }

    // Saved models the provider no longer lists (or typed IDs) stay visible.
    var options: [ProviderModel] { candidates + profile.models.filter { saved in !candidates.contains { $0.id == saved.id } } + typedOptions }
    private var typedOptions: [ProviderModel] {
        chosen.filter { id in !candidates.contains { $0.id == id } && !profile.models.contains { $0.id == id } }.map { ProviderModel(id: $0, label: $0) }
    }
    var visible: [ProviderModel] {
        let text = query.trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? options : options.filter { ($0.label + " " + $0.id).localizedCaseInsensitiveContains(text) }
    }
    var ordered: [String] { chosen.contains(defaultModel) ? [defaultModel] + chosen.filter { $0 != defaultModel } : chosen }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Choose models").font(.system(size: 12, weight: .medium))
                Spacer()
                Text("\(chosen.count) chosen · up to \(ModelProviders.maximumModels)").font(.system(size: 11)).foregroundStyle(campMuted)
            }
            HStack(spacing: 8) {
                HStack { Image(systemName: "magnifyingglass"); TextField("Find a model", text: $query).textFieldStyle(.plain) }
                    .font(.system(size: 12)).foregroundStyle(campMuted).padding(7).background(.white).clipShape(RoundedRectangle(cornerRadius: 7))
                    .overlay(RoundedRectangle(cornerRadius: 7).stroke(campInk.opacity(0.1)))
                Button("Use recommended") { chosen = ModelProviders.recommended(candidates); defaultModel = chosen.first ?? "" }
                    .font(.system(size: 12)).disabled(candidates.isEmpty)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(visible) { option in row(option) }
                    if visible.isEmpty { Text(candidates.isEmpty ? "This endpoint doesn't list models. Add a model ID below" : "No models match").font(.system(size: 11)).foregroundStyle(campMuted).padding(8) }
                }
            }.frame(height: min(260, max(60, CGFloat(visible.count) * 40)))
            if profile.preset == "custom" {
                HStack {
                    TextField("Add a model ID", text: $typed).onSubmit(addTyped)
                    Button("Add", action: addTyped).disabled(typed.trimmingCharacters(in: .whitespaces).isEmpty || chosen.count >= ModelProviders.maximumModels)
                }.font(.system(size: 12))
            }
            HStack(alignment: .bottom) {
                CampSettingsField("Default model") {
                    CampDropdown(title: options.first { $0.id == defaultModel }?.label ?? (defaultModel.isEmpty ? "Choose a model" : defaultModel), accessibilityLabel: "Default model",
                        entries: chosen.map { id in CampMenuEntry(title: options.first { $0.id == id }?.label ?? id, checked: id == defaultModel, action: { defaultModel = id }) })
                }.frame(width: 240)
                Spacer()
                Button("Cancel", action: cancel)
                Button("Save models") { save(ordered) }.buttonStyle(.borderedProminent).tint(campGreen).disabled(busy || chosen.isEmpty)
            }.font(.system(size: 12))
        }.padding(12).background(campGreen.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 9))
    }

    private func row(_ option: ProviderModel) -> some View {
        let checked = chosen.contains(option.id)
        return Toggle(isOn: Binding(get: { checked }, set: { on in
            if on { if !chosen.contains(option.id) && chosen.count < ModelProviders.maximumModels { chosen.append(option.id) } }
            else { chosen.removeAll { $0 == option.id } }
            if !chosen.contains(defaultModel) { defaultModel = chosen.first ?? "" }
        })) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(option.label).font(.system(size: 12))
                    ForEach(Self.tags(option), id: \.self) { tag in
                        Text(tag).font(.system(size: 9)).foregroundStyle(campGreen).padding(.horizontal, 5).padding(.vertical, 1).background(campGreen.opacity(0.1)).clipShape(Capsule())
                    }
                }
                if option.label != option.id { Text(option.id).font(.system(size: 10, design: .monospaced)).foregroundStyle(campMuted).lineLimit(1) }
            }
        }.toggleStyle(.checkbox).disabled(!checked && chosen.count >= ModelProviders.maximumModels).padding(.vertical, 4).padding(.horizontal, 4)
    }

    static func tags(_ option: ProviderModel) -> [String] {
        var tags: [String] = []
        if option.coding { tags.append("Coding") }
        if !option.efforts.isEmpty { tags.append("Reasoning") }
        if option.vision { tags.append("Images") }
        if option.contextWindow >= 1000 { tags.append("\(option.contextWindow >= 1_000_000 ? "\(option.contextWindow / 1_000_000)M" : "\(option.contextWindow / 1000)K") context") }
        return tags
    }

    private func addTyped() {
        let id = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !chosen.contains(id), chosen.count < ModelProviders.maximumModels else { return }
        chosen.append(id); typed = ""
        if defaultModel.isEmpty { defaultModel = id }
    }
}

struct AddModelProviderButton: View {
    @ObservedObject var providers: ModelProviders
    var body: some View {
        if !providers.adding && !providers.profiles.isEmpty { Button("Add provider") { providers.adding = true; providers.selectedID = "" } }
    }
}
