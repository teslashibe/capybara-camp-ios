import SwiftUI
import AppKit

func abbreviatedHome(_ path: String) -> String {
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    return path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
}

extension CampStore {
    func showModelProviders(profile: String? = nil, replaceKey: Bool = false, adding: Bool = false) {
        if let profile { modelProviders.selectedID = profile }
        if replaceKey, let profile { modelProviders.replacingKey = profile; modelProviders.choosingModels = ""; modelProviders.editing = "" }
        if adding { modelProviders.adding = true; modelProviders.selectedID = "" }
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
        bannerAction = CampBannerAction(message: banner, title: "Add key") { [weak self] in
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
    @State private var editName = ""
    @State private var editURL = ""
    @State private var editHeaders = ""
    @State private var editKey = ""
    @State private var removing: ProviderProfile?

    init(store: CampStore) { self.store = store; self.providers = store.modelProviders }

    private var showsAddForm: Bool { providers.adding || providers.profiles.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Model providers").font(.headline)
            Text("Run Codex with models from Venice AI, OpenRouter, Hugging Face or an endpoint you host, each in its own sidebar profile")
                .font(.system(size: 12)).foregroundStyle(campMuted).fixedSize(horizontal: false, vertical: true)
            ForEach(providers.profiles) { profile in card(profile) }
            if showsAddForm { addForm }
            // A message whose form is gone, such as after Remove.
            if !providers.profiles.contains(where: { $0.profile == providers.focus }) && !(providers.focus.isEmpty && showsAddForm) { status(nil) }
        }.textFieldStyle(.roundedBorder)
            .task { await providers.refresh() }
            .confirmationDialog("Remove \(removing?.name ?? "this provider")?", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), titleVisibility: .visible) {
                if let profile = removing {
                    Button("Remove \(profile.name)", role: .destructive) { Task { await providers.remove(profile) }; removing = nil }
                }
                Button("Cancel", role: .cancel) { removing = nil }
            } message: {
                if let profile = removing { Text(Self.removeMessage(profile)) }
            }
    }

    static func removeMessage(_ profile: ProviderProfile) -> String {
        let folder = abbreviatedHome(profile.profile), provider = profile.problem == nil ? profile.providerName : "this provider"
        return "Camp deletes its key from the Keychain. Its sessions stay in \(folder) and you can still read them, but they can't run again in Camp. Adding \(provider) again creates a new profile."
    }

    private func card(_ profile: ProviderProfile) -> some View {
        let selected = providers.selectedID == profile.profile
        return VStack(alignment: .leading, spacing: 12) {
            CampPlainButton {
                providers.selectedID = selected ? "" : profile.profile
                providers.replacingKey = ""; providers.choosingModels = ""; providers.editing = ""; replacement = ""
            } label: {
                HStack(alignment: .top, spacing: 9) {
                    ProviderMark(provider: "Codex", size: 18)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(profile.name).font(.system(size: 13, weight: .medium))
                        Text(subtitle(profile)).font(.system(size: 11)).foregroundStyle(campMuted)
                    }
                    Spacer()
                    if profile.problem == nil { keyStatus(profile) }
                    Image(systemName: selected ? "chevron.up" : "chevron.down").font(.system(size: 9)).foregroundStyle(campMuted).padding(.top, 3)
                }.contentShape(Rectangle())
            }.accessibilityLabel(profile.name == profile.providerName || profile.problem != nil ? profile.name : "\(profile.name), \(profile.providerName)")
                .accessibilityValue(Self.spokenState(profile, expanded: selected, keySaved: providers.hasKey(profile)))
            if selected { if profile.problem == nil { details(profile) } else { damaged(profile) } }
            if providers.showsStatus(for: profile.profile) { status(profile) }
        }.padding(13).frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(selected ? 0.9 : 0.7)).clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private func subtitle(_ profile: ProviderProfile) -> String {
        if profile.problem != nil { return "Damaged · \(abbreviatedHome(profile.profile))" }
        let count = ModelProviders.count(profile.models.count)
        return profile.name == profile.providerName ? count : "\(profile.providerName) · \(count)"
    }

    static func spokenState(_ profile: ProviderProfile, expanded: Bool, keySaved: Bool) -> String {
        var parts = [expanded ? "Expanded" : "Collapsed"]
        if profile.problem != nil { parts.append("damaged") }
        else {
            parts.append(ModelProviders.count(profile.models.count))
            parts.append(keySaved ? "key saved" : profile.keyRequired ? "no key yet" : "no key")
        }
        return parts.joined(separator: ", ")
    }

    private func keyStatus(_ profile: ProviderProfile) -> some View {
        let saved = providers.hasKey(profile)
        return Label(saved ? "Key saved" : profile.keyRequired ? "No key yet" : "No key", systemImage: saved ? "checkmark.circle" : "key")
            .font(.system(size: 11)).foregroundStyle(saved || !profile.keyRequired ? campMuted : campWarning)
    }

    private func damaged(_ profile: ProviderProfile) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(profile.problem ?? "").font(.system(size: 12)).foregroundStyle(campWarning).fixedSize(horizontal: false, vertical: true)
            info("Folder", abbreviatedHome(profile.profile), monospaced: true)
            HStack { Spacer(); Button("Remove", role: .destructive) { removing = profile } }.font(.system(size: 12)).disabled(!providers.working.isEmpty)
        }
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
                    providers.replacingKey = ""; providers.editing = ""; providers.choosingModels = profile.profile
                    Task { await providers.loadCandidates(profile) }
                }
                Button("Refresh models") { Task { await providers.refreshModels(profile) } }
                Button(providers.hasKey(profile) ? "Replace key" : "Add key") { providers.choosingModels = ""; providers.editing = ""; providers.replacingKey = profile.profile; replacement = "" }
                Button("Edit") { beginEdit(profile) }
                Spacer()
                if store.sources.contains(where: { $0.id == profile.sourceID }) { Button("New session") { startSession(profile) } }
                Button("Remove", role: .destructive) { removing = profile }
            }.font(.system(size: 12)).disabled(!providers.working.isEmpty)
            if providers.replacingKey == profile.profile { keyForm(profile) }
            if providers.editing == profile.profile { editForm(profile) }
            if providers.choosingModels == profile.profile, let candidates = providers.candidates[profile.profile] {
                ProviderModelChooser(profile: profile, candidates: candidates, busy: !providers.working.isEmpty,
                    save: { ids in Task { await providers.saveModels(profile, ids: ids) } },
                    cancel: { providers.choosingModels = "" }).id(profile.profile + ":" + profile.modelsUpdatedAt)
            }
        }
    }

    private func startSession(_ profile: ProviderProfile) {
        store.sourceSheet = false
        Task { try? await Task.sleep(for: .milliseconds(350)); store.newSession(profile.sourceID) }
    }

    // Progress, errors and notices for the form that started them.
    @ViewBuilder private func status(_ profile: ProviderProfile?) -> some View {
        let preset = profile.flatMap { ModelProviderPreset.named($0.preset) } ?? (profile == nil && providers.focus.isEmpty ? current : nil)
        if !providers.working.isEmpty {
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text(providers.working) }.font(.system(size: 12)).foregroundStyle(campMuted)
        } else if !providers.error.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Label(providers.error, systemImage: "exclamationmark.circle").foregroundStyle(campWarning)
                if !providers.detail.isEmpty { Text(providers.detail).foregroundStyle(campMuted).padding(.leading, 22) }
                if let preset, let url = preset.keysURL, ModelProviderPreset.dashboardErrors.contains(providers.error) {
                    Link("Open \(preset.name) dashboard", destination: url).padding(.leading, 22)
                }
                if ModelProviderPreset.needsCodex(providers.error) { Link("Set up Codex", destination: ModelProviderPreset.codexSetupURL).padding(.leading, 22) }
            }.font(.system(size: 12)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        } else if !providers.notice.isEmpty {
            HStack(spacing: 10) {
                Label(providers.notice, systemImage: "checkmark.circle").foregroundStyle(campGreen)
                if let profile, providers.ready == profile.profile, store.sources.contains(where: { $0.id == profile.sourceID }) {
                    Button("New session") { startSession(profile) }.controlSize(.small)
                }
            }.font(.system(size: 12))
        }
    }

    private func info(_ label: String, _ value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).frame(width: 100, alignment: .leading).foregroundStyle(campMuted)
            Text(value).font(.system(size: 11, design: monospaced ? .monospaced : .default)).lineLimit(3).textSelection(.enabled)
        }.font(.system(size: 11))
    }

    private func keyField(_ preset: ModelProviderPreset, text: Binding<String>, prompt: String, accessibility: String, submit: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            SecureField(prompt, text: text).accessibilityLabel(accessibility).onSubmit(submit)
            if let url = preset.keysURL { Link("Get a key", destination: url).font(.system(size: 11)).fixedSize() }
        }
    }

    private func keyForm(_ profile: ProviderProfile) -> some View {
        let preset = ModelProviderPreset.named(profile.preset) ?? current
        let blank = replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 8) {
            CampSettingsField("API key for \(profile.name)") {
                keyField(preset, text: $replacement, prompt: !profile.keyRequired ? "Optional for an endpoint on this Mac" : providers.hasKey(profile) ? "Paste the new key" : "Paste your key",
                    accessibility: "API key for \(profile.name)") { if !blank && providers.working.isEmpty { replaceKey(profile) } }
            }
            Text("Camp checks the key with one short request before saving it").font(.system(size: 11)).foregroundStyle(campMuted)
            HStack {
                Spacer()
                Button("Cancel") { providers.replacingKey = ""; replacement = "" }
                Button("Check and save") { replaceKey(profile) }.buttonStyle(.borderedProminent).tint(campGreen)
                    .disabled(blank || !providers.working.isEmpty)
            }.font(.system(size: 12))
        }.padding(12).background(campGreen.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 9))
    }

    private func replaceKey(_ profile: ProviderProfile) {
        let value = replacement
        Task { if await providers.replaceKey(profile, key: value) { replacement = "" } }
    }

    private func beginEdit(_ profile: ProviderProfile) {
        providers.replacingKey = ""; providers.choosingModels = ""; providers.editing = profile.profile
        editName = profile.name; editURL = profile.baseURL; editHeaders = ModelProviders.headerText(profile.headers); editKey = ""
    }

    // A new URL moves the key to a new Keychain account, so a profile with a
    // key needs it again.
    private func editForm(_ profile: ProviderProfile) -> some View {
        let custom = profile.preset == "custom"
        let urlChanged = custom && editURL.trimmingCharacters(in: .whitespacesAndNewlines) != profile.baseURL
        let needsKey = urlChanged && providers.hasKey(profile) && editKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let blankName = editName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return VStack(alignment: .leading, spacing: 10) {
            CampSettingsField("Name") { TextField(profile.providerName, text: $editName).accessibilityLabel("Name") }
            if custom {
                CampSettingsField("Base URL") { TextField("https://example.com/v1", text: $editURL).accessibilityLabel("Base URL") }
                CampSettingsField("Headers") { headerEditor($editHeaders) }
                CampSettingsField("API key") {
                    SecureField(urlChanged && providers.hasKey(profile) ? "Paste the key for the new URL" : "Optional · Leave empty to keep the current key", text: $editKey).accessibilityLabel("API key")
                }
                Text("Changing the URL needs the key again, and Camp checks the endpoint before saving").font(.system(size: 11)).foregroundStyle(campMuted).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { providers.editing = "" }
                Button("Save") { saveEdit(profile) }.buttonStyle(.borderedProminent).tint(campGreen)
                    .disabled(blankName || needsKey || !providers.working.isEmpty)
            }.font(.system(size: 12))
        }.padding(12).background(campGreen.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius: 9))
    }

    private func saveEdit(_ profile: ProviderProfile) {
        let parsed: [String: String]
        do { parsed = profile.preset == "custom" ? try ModelProviders.headers(editHeaders) : [:] }
        catch { providers.editing = profile.profile; providers.error = error.localizedDescription; providers.detail = ""; return }
        let name = editName, url = editURL, value = editKey
        Task { if await providers.edit(profile, name: name, baseURL: url, headers: parsed, key: value) { editKey = "" } }
    }

    private func headerEditor(_ text: Binding<String>) -> some View {
        TextEditor(text: text).font(.system(size: 11, design: .monospaced)).scrollContentBackground(.hidden).frame(height: 54).padding(4).background(.white)
            .clipShape(RoundedRectangle(cornerRadius: 6)).overlay(RoundedRectangle(cornerRadius: 6).stroke(campInk.opacity(0.13)))
            .overlay(alignment: .topLeading) {
                if text.wrappedValue.isEmpty {
                    Text("Optional · One Name: value per line").font(.system(size: 11)).foregroundStyle(campMuted).padding(.horizontal, 9).padding(.vertical, 4).allowsHitTesting(false)
                }
            }.accessibilityLabel("Headers")
    }

    private var current: ModelProviderPreset { ModelProviderPreset.named(preset) ?? ModelProviderPreset.all[0] }
    private var canAdd: Bool {
        providers.working.isEmpty && (preset == "custom" ? !baseURL.trimmingCharacters(in: .whitespaces).isEmpty : !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
    private var addForm: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add a model provider").font(.system(size: 13, weight: .medium))
            CampSegmentedControl(options: ModelProviderPreset.all.map { ($0.id, $0.shortName) }, selection: $preset).accessibilityLabel("Provider")
            if preset == "custom" {
                CampSettingsField("Base URL") { TextField("https://example.com/v1", text: $baseURL).accessibilityLabel("Base URL") }
            }
            CampSettingsField("API key") {
                keyField(current, text: $key, prompt: preset == "custom" ? "Optional for an endpoint on this Mac" : "Paste your key", accessibility: "API key") { if canAdd { add() } }
            }
            Text(preset == "custom" ? "Use HTTPS, or plain HTTP only for an endpoint on this Mac, and put the key in the key field, not a header. Camp checks the endpoint with one short request." : current.keyHint + ". Camp checks it with one short request, then keeps it in this Mac's Keychain.")
                .font(.system(size: 11)).foregroundStyle(campMuted).fixedSize(horizontal: false, vertical: true)
            CampSettingsField("Name (optional)") { TextField(current.name, text: $name).accessibilityLabel("Name (optional)") }
            if preset == "custom" {
                CampSettingsField("Headers") { headerEditor($headers) }
                CampSettingsField("Model ID") { TextField("Needed when the endpoint doesn't list its models", text: $model).accessibilityLabel("Model ID") }
            }
            if providers.showsStatus(for: "") { status(nil) }
            HStack {
                Spacer()
                if !providers.profiles.isEmpty { Button("Cancel") { providers.adding = false; key = "" } }
                Button("Check and save") { add() }.buttonStyle(.borderedProminent).tint(campGreen).disabled(!canAdd)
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

// The helper lists every tool-capable model, best first; the user keeps up to
// 40. The first chosen model is the profile's default.
struct ProviderModelChooser: View {
    let profile: ProviderProfile
    let candidates: [ProviderModel]
    let busy: Bool
    let save: ([String]) -> Void
    let cancel: () -> Void
    // The models chosen when the list opened lead it, so a long list never
    // hides them; rows don't move while the user ticks them.
    private let leading: [String]
    @State private var chosen: [String]
    @State private var defaultModel: String
    @State private var query = ""
    @State private var typed = ""

    init(profile: ProviderProfile, candidates: [ProviderModel], busy: Bool, save: @escaping ([String]) -> Void, cancel: @escaping () -> Void) {
        self.profile = profile; self.candidates = candidates; self.busy = busy; self.save = save; self.cancel = cancel
        let saved = profile.models.map(\.id)
        leading = saved.isEmpty ? ModelProviders.recommended(candidates) : saved
        _chosen = State(initialValue: leading)
        _defaultModel = State(initialValue: leading.first ?? "")
    }

    // Saved models the provider no longer lists, and typed IDs, stay visible.
    var options: [ProviderModel] {
        let all = candidates + profile.models.filter { saved in !candidates.contains { $0.id == saved.id } } + typedOptions
        return leading.compactMap { id in all.first { $0.id == id } } + all.filter { !leading.contains($0.id) }
    }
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
                Text("\(chosen.count) chosen · up to \(ModelProviders.maximumModels) · \(candidates.count) available").font(.system(size: 11)).foregroundStyle(campMuted)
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
                    Button("Add model ID", action: addTyped).disabled(typed.trimmingCharacters(in: .whitespaces).isEmpty || chosen.count >= ModelProviders.maximumModels)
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
        if !providers.adding && !providers.profiles.isEmpty { Button("Add a model provider") { providers.adding = true; providers.selectedID = "" } }
    }
}
