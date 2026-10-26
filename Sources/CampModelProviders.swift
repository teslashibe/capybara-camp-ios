import Foundation
import Security

// The model provider behind a Camp-managed Codex profile. The session and
// source provider stays "Codex": it names the harness, not the vendor.
struct ModelProviderBackend: Codable, Equatable, Hashable, Sendable {
    let preset: String
    let providerID: String
    let name: String
    // The Keychain account the helper records as key_account. The helper
    // refuses a key read from any other account, so a rewritten profile never
    // receives the key it used to have.
    let keyAccount: String
    var keyRequired: Bool { preset != "custom" }
    var providerName: String { ModelProviderPreset.named(preset)?.name ?? name }
}

extension CampSession {
    // Cards, rails and messages name the provider profile; the mark stays Codex.
    var displayProvider: String { backend?.name ?? provider }
}

struct ModelProviderPreset: Identifiable {
    let id: String
    let name: String
    let shortName: String
    let keyHint: String
    // Where the provider's keys are made and its errors are fixed.
    var keysURL: URL? = nil
    static let all = [
        ModelProviderPreset(id: "venice", name: "Venice AI", shortName: "Venice AI", keyHint: "Create an API key in your Venice account settings", keysURL: URL(string: "https://venice.ai/settings/api")),
        ModelProviderPreset(id: "openrouter", name: "OpenRouter", shortName: "OpenRouter", keyHint: "Create an API key in your OpenRouter account", keysURL: URL(string: "https://openrouter.ai/settings/keys")),
        ModelProviderPreset(id: "huggingface", name: "Hugging Face", shortName: "Hugging Face", keyHint: "Use a token with the Make calls to Inference Providers permission", keysURL: URL(string: "https://huggingface.co/settings/tokens")),
        ModelProviderPreset(id: "custom", name: "Custom endpoint", shortName: "Custom", keyHint: "Optional for an endpoint on this Mac"),
    ]
    static func named(_ id: String) -> ModelProviderPreset? { all.first { $0.id == id } }
    // Check failures the provider's own dashboard fixes.
    static let dashboardErrors: Set<String> = [
        "The key was refused. Check it in the provider's dashboard",
        "This token can't call Inference Providers. Create a token with that permission",
        "The provider account is out of credit or over its spend limit",
    ]
    static let codexSetupURL = URL(string: "https://learn.chatgpt.com/docs/cli")!
    // The helper's refusals that installing or updating Codex fixes.
    static func needsCodex(_ error: String) -> Bool { error.hasPrefix("Install Codex") || error.hasPrefix("Model provider profiles need Codex") }
}

struct ProviderModel: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    var description: String? = nil
    var efforts: [String] = []
    var defaultEffort: String? = nil
    var contextWindow: Int64 = 0
    var vision = false
    var coding = false
    private enum CodingKeys: String, CodingKey {
        case id, label, description, efforts, vision, coding
        case defaultEffort = "default_effort", contextWindow = "context_window"
    }
    init(id: String, label: String, efforts: [String] = [], contextWindow: Int64 = 0, vision: Bool = false, coding: Bool = false) {
        self.id = id; self.label = label; self.efforts = efforts; self.contextWindow = contextWindow; self.vision = vision; self.coding = coding
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? id
        description = try c.decodeIfPresent(String.self, forKey: .description)
        efforts = try c.decodeIfPresent([String].self, forKey: .efforts) ?? []
        defaultEffort = try c.decodeIfPresent(String.self, forKey: .defaultEffort)
        contextWindow = try c.decodeIfPresent(Int64.self, forKey: .contextWindow) ?? 0
        vision = try c.decodeIfPresent(Bool.self, forKey: .vision) ?? false
        coding = try c.decodeIfPresent(Bool.self, forKey: .coding) ?? false
    }
}

struct ProviderProfile: Codable, Identifiable, Equatable, Sendable {
    let profile: String
    let sourceID: String
    let preset: String
    let name: String
    let providerID: String
    let baseURL: String
    var headers: [String: String]
    let keyAccount: String
    let keyRequired: Bool
    var modelsUpdatedAt: String
    var defaultModel: String
    var models: [ProviderModel]
    // Set for a home whose record Camp can't use; it can only be removed.
    var problem: String? = nil
    var id: String { profile }
    var providerName: String { ModelProviderPreset.named(preset)?.name ?? name }
    private enum CodingKeys: String, CodingKey {
        case profile, preset, name, headers, models, problem
        case sourceID = "source_id", providerID = "provider_id", baseURL = "base_url", keyAccount = "key_account"
        case keyRequired = "key_required", modelsUpdatedAt = "models_updated_at", defaultModel = "default_model"
    }
}

struct ProviderCheck: Codable, Equatable, Sendable {
    let ok: Bool
    let code: String
    let message: String
    var detail: String? = nil
    var step: String? = nil
    var status: Int? = nil
    var model: String? = nil
    var candidates: [ProviderModel] = []
}

struct ModelProviderKeyMissing: LocalizedError, Equatable {
    let profile: String
    let provider: String
    var errorDescription: String? { "\(provider) needs an API key" }
}

protocol ModelProviderKeyStore: Sendable {
    func read(account: String) throws -> String?
    func contains(account: String) -> Bool
    func save(_ key: String, account: String, label: String) throws
    func remove(account: String) throws
    // Every account Camp holds a key for, so keys left without a profile can
    // be deleted.
    func accounts() -> [String]
}

// The login Keychain, like CampKeychain: ad hoc builds have no access group.
// Errors never include the key.
struct ModelProviderKeychain: ModelProviderKeyStore {
    private let service = "com.capybaracamp.model-providers"
    func read(account: String) throws -> String? {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
            kSecAttrAccount: account, kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data, let key = String(data: data, encoding: .utf8) else {
            throw CampError.message("Camp couldn't read this provider's key from the Keychain")
        }
        return key
    }
    // Attributes only, so listing profiles never asks for the key itself.
    func contains(account: String) -> Bool {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
            kSecAttrAccount: account, kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitOne]
        var result: CFTypeRef?
        return SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess
    }
    func save(_ key: String, account: String, label: String) throws {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
        let data = Data(key.utf8)
        let update: [CFString: Any] = [kSecValueData: data, kSecAttrLabel: label]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            // The login keychain ignores accessibility classes; the item's ACL
            // names this app and the item never syncs.
            var insert = query; insert[kSecValueData] = data; insert[kSecAttrLabel] = label
            guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else { throw CampError.message("Camp couldn't save this key in the Keychain") }
        } else if status != errSecSuccess { throw CampError.message("Camp couldn't save this key in the Keychain") }
    }
    func remove(account: String) throws {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound { throw CampError.message("Camp couldn't delete this key from the Keychain") }
    }
    func accounts() -> [String] {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service,
            kSecReturnAttributes: true, kSecMatchLimit: kSecMatchLimitAll]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let items = result as? [[CFString: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount] as? String }
    }
}

#if CAMP_TESTING || CAMP_DEVELOPMENT
final class MemoryModelProviderKeys: ModelProviderKeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    func read(account: String) throws -> String? { lock.lock(); defer { lock.unlock() }; return values[account] }
    func contains(account: String) -> Bool { lock.lock(); defer { lock.unlock() }; return values[account] != nil }
    func save(_ key: String, account: String, label: String) throws { lock.lock(); defer { lock.unlock() }; values[account] = key }
    func remove(account: String) throws { lock.lock(); defer { lock.unlock() }; values[account] = nil }
    func accounts() -> [String] { lock.lock(); defer { lock.unlock() }; return Array(values.keys) }
}
#endif

enum ModelProviderKeys {
    // Every launch path (chat, queue, planning, implementation, worker) reads
    // its key here just before writing the helper's stdin, and nowhere else.
    @MainActor static var store: ModelProviderKeyStore = {
        #if CAMP_TESTING
        return MemoryModelProviderKeys()
        #elseif CAMP_DEVELOPMENT
        if ProcessInfo.processInfo.environment["CAMP_DEV_EPHEMERAL_CREDENTIALS"] == "1" { return MemoryModelProviderKeys() }
        return ModelProviderKeychain()
        #else
        return ModelProviderKeychain()
        #endif
    }()
    @MainActor static func key(for session: CampSession) throws -> String? {
        guard let backend = session.backend else { return nil }
        let key = try store.read(account: backend.keyAccount) ?? ""
        if key.isEmpty && backend.keyRequired { throw ModelProviderKeyMissing(profile: session.root, provider: backend.providerName) }
        return key.isEmpty ? nil : key
    }
}

// Model providers in the sources sheet. The helper owns profiles on disk;
// this store owns their keys and keeps the list the tab shows.
@MainActor final class ModelProviders: ObservableObject {
    static let recommendedCount = 8
    static let maximumModels = 40
    static let attachedSessionsRefusal = "Attached sessions don't work with model provider profiles yet. Remove them and send again"
    @Published private(set) var profiles: [ProviderProfile] = []
    @Published private(set) var candidates: [String: [ProviderModel]] = [:]
    @Published private(set) var savedKeys: Set<String> = []
    @Published private(set) var working = ""
    // The form a status message belongs to: a profile path, or "" for the
    // add form, so messages show beside the control that caused them.
    @Published private(set) var focus = ""
    @Published var selectedID = ""
    @Published var adding = false
    @Published var replacingKey = ""
    @Published var editing = ""
    @Published var choosingModels = ""
    @Published var error = ""
    @Published var detail = ""
    @Published var notice = ""
    // A profile added in this sheet; its notice offers a first session.
    @Published var ready = ""
    let keys: ModelProviderKeyStore
    var changed: (() -> Void)?
    // Called after a key is saved, so a new session waiting on it can resume.
    var keySaved: ((ProviderProfile) -> Void)?
    // The bundled helper; tests and the UI audit replace it.
    var call: (String, Data) async throws -> Data
    private struct Saved: Decodable { let profile: ProviderProfile }
    private struct Listed: Decodable { let profile: ProviderProfile; let candidates: [ProviderModel]; let selected: [String] }
    private struct Profiles: Decodable { let profiles: [ProviderProfile] }

    init(keys: ModelProviderKeyStore, call: @escaping (String, Data) async throws -> Data = { try await Bridge.call($0, input: $1) }) {
        self.keys = keys; self.call = call
    }
    var selection: ProviderProfile? { profiles.first { $0.profile == selectedID } }
    func hasKey(_ profile: ProviderProfile) -> Bool { savedKeys.contains(profile.keyAccount) }
    func showsStatus(for target: String) -> Bool { focus == target && !(working.isEmpty && error.isEmpty && notice.isEmpty) }
    // An error found in a form before the helper runs, shown beside that form.
    func fail(_ message: String, for target: String) { focus = target; error = message; detail = ""; notice = "" }

    // The helper lists candidates best first: the provider's own picks, then
    // coding models, then the rest.
    static func recommended(_ candidates: [ProviderModel]) -> [String] {
        Array(candidates.prefix(recommendedCount).map(\.id))
    }
    static func headers(_ text: String) throws -> [String: String] {
        var result: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) where !line.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let colon = line.firstIndex(of: ":") else { throw CampError.message("Write each header as Name: value on its own line") }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces), value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !value.isEmpty else { throw CampError.message("Write each header as Name: value on its own line") }
            result[name] = value
        }
        return result
    }
    static func headerText(_ headers: [String: String]) -> String {
        headers.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
    }

    func refresh() async {
        do {
            let listed = try JSONDecoder().decode(Profiles.self, from: await call("provider-profiles", Data("{}".utf8))).profiles
            profiles = listed
            removeOrphanedKeys(listed)
            savedKeys = Set(listed.filter { $0.problem == nil && keys.contains(account: $0.keyAccount) }.map(\.keyAccount))
            if selection == nil { selectedID = listed.first?.profile ?? "" }
        } catch { self.error = error.localizedDescription }
    }

    // Deletes keys no profile uses: the folder was deleted or unregistered
    // outside Camp, or a new endpoint moved the profile to another account. A
    // home whose record this helper can't list (damaged, or outside a
    // development fixture) keeps its key.
    private func removeOrphanedKeys(_ listed: [ProviderProfile]) {
        let used = Set(listed.filter { $0.problem == nil }.map(\.keyAccount))
        for account in keys.accounts() where !used.contains(account) {
            guard let home = Self.home(ofAccount: account) else { continue }
            let listedHome = listed.contains { $0.profile == home && $0.problem == nil }
            guard listedHome || !FileManager.default.fileExists(atPath: home + "/camp-provider.json") else { continue }
            try? keys.remove(account: account)
        }
    }
    // key_account is <provider id>@<home>, with #<12 hex digits> for a custom
    // endpoint.
    static func home(ofAccount account: String) -> String? {
        guard let at = account.firstIndex(of: "@") else { return nil }
        var home = String(account[account.index(after: at)...])
        if let hash = home.lastIndex(of: "#"), home.distance(from: hash, to: home.endIndex) == 13, home[home.index(after: hash)...].allSatisfy(\.isHexDigit) {
            home = String(home[..<hash])
        }
        return home.hasPrefix("/") ? home : nil
    }

    // Check first so a failure shows the provider's own detail, then save with
    // a recommended selection and keep the key under the profile's account.
    func add(preset: String, name: String, baseURL: String, headers: [String: String], model: String, key: String) async -> ProviderProfile? {
        guard begin("Checking the connection…", focus: "") else { return nil }
        defer { working = "" }
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines), model = model.trimmingCharacters(in: .whitespacesAndNewlines)
        var draft: [String: Any] = ["preset": preset]
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !label.isEmpty { draft["name"] = label }
        if preset == "custom" {
            draft["base_url"] = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            if !headers.isEmpty { draft["headers"] = headers }
        }
        var request: [String: Any] = ["draft": draft]
        if !key.isEmpty { request["key"] = key }
        if !model.isEmpty { request["model"] = model }
        do {
            let check = try JSONDecoder().decode(ProviderCheck.self, from: await call("provider-check", JSONSerialization.data(withJSONObject: request)))
            guard check.ok else { error = check.message; detail = check.detail ?? ""; return nil }
            var ids = Self.recommended(check.candidates)
            if !model.isEmpty { ids.removeAll { $0 == model }; ids.insert(model, at: 0) }
            working = "Saving the profile…"
            var save = draft
            save["models"] = Array(ids.prefix(Self.maximumModels))
            if !key.isEmpty { save["key"] = key }
            let profile = try JSONDecoder().decode(Saved.self, from: await call("provider-save", JSONSerialization.data(withJSONObject: save))).profile
            upsert(profile)
            candidates[profile.profile] = check.candidates
            selectedID = profile.profile; adding = false; choosingModels = ""
            if !key.isEmpty && !storeKey(key, for: profile) { focus = profile.profile; changed?(); return profile }
            focus = profile.profile; ready = profile.profile
            notice = "\(profile.name) is ready with \(Self.count(profile.models.count))"
            changed?()
            return profile
        } catch { self.error = error.localizedDescription; return nil }
    }

    @discardableResult
    func loadCandidates(_ profile: ProviderProfile) async -> Bool {
        guard begin("Reading the provider's models…", focus: profile.profile) else { return false }
        defer { working = "" }
        do { return try await list(profile, models: nil) != nil } catch { report(error, profile); return false }
    }

    @discardableResult
    func saveModels(_ profile: ProviderProfile, ids: [String]) async -> Bool {
        guard !ids.isEmpty else { focus = profile.profile; error = "Choose at least one model"; return false }
        guard ids.count <= Self.maximumModels else { focus = profile.profile; error = "Choose up to 40 models"; return false }
        guard begin("Saving models…", focus: profile.profile) else { return false }
        defer { working = "" }
        do {
            guard let saved = try await list(profile, models: ids) else { return false }
            choosingModels = ""; notice = "Saved \(Self.count(saved.models.count))"; changed?()
            return true
        } catch { report(error, profile); return false }
    }

    // Lists the provider again and rewrites the catalog, keeping the saved
    // models it still offers, so names, context windows and efforts are current.
    @discardableResult
    func refreshModels(_ profile: ProviderProfile) async -> Bool {
        guard begin("Refreshing models…", focus: profile.profile) else { return false }
        defer { working = "" }
        do {
            guard let listed = try await list(profile, models: nil) else { return false }
            let offered = candidates[listed.profile] ?? []
            var keep = listed.models.map(\.id).filter { id in profile.preset == "custom" || offered.contains { $0.id == id } }
            if keep.isEmpty { keep = Self.recommended(offered) }
            guard !keep.isEmpty else { error = "The provider lists no models that can call tools"; return false }
            guard let saved = try await list(listed, models: keep) else { return false }
            notice = "Models refreshed · \(Self.count(saved.models.count))"; changed?()
            return true
        } catch { report(error, profile); return false }
    }

    // Saving with a key runs the helper's connection check first.
    @discardableResult
    func replaceKey(_ profile: ProviderProfile, key: String) async -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { focus = profile.profile; error = "Enter the provider's API key"; return false }
        guard begin("Checking the key…", focus: profile.profile) else { return false }
        defer { working = "" }
        do {
            let request: [String: Any] = ["profile": profile.profile, "key": key, "key_account": profile.keyAccount]
            let saved = try JSONDecoder().decode(Saved.self, from: await call("provider-save", JSONSerialization.data(withJSONObject: request))).profile
            upsert(saved)
            guard storeKey(key, for: saved) else { return false }
            replacingKey = ""; notice = "Key saved in the Keychain"
            keySaved?(saved)
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    // Renames a profile, or for a custom endpoint changes its URL and headers.
    // A new URL moves the profile to a new Keychain account, so the old key
    // is deleted and a key given here is saved under the new one.
    @discardableResult
    func edit(_ profile: ProviderProfile, name: String, baseURL: String, headers: [String: String], key: String) async -> Bool {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines), baseURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpointChanged = profile.preset == "custom" && (baseURL != profile.baseURL || headers != profile.headers)
        guard begin(endpointChanged || !key.isEmpty ? "Checking the connection…" : "Saving…", focus: profile.profile) else { return false }
        defer { working = "" }
        var request: [String: Any] = ["profile": profile.profile, "name": name.trimmingCharacters(in: .whitespacesAndNewlines)]
        if profile.preset == "custom" { request["base_url"] = baseURL; request["headers"] = headers }
        if !key.isEmpty { request["key"] = key; request["key_account"] = profile.keyAccount }
        do {
            let saved = try JSONDecoder().decode(Saved.self, from: await call("provider-save", JSONSerialization.data(withJSONObject: request))).profile
            upsert(saved); editing = ""
            if saved.keyAccount != profile.keyAccount { try? keys.remove(account: profile.keyAccount); savedKeys.remove(profile.keyAccount) }
            if !key.isEmpty && !storeKey(key, for: saved) { changed?(); return false }
            notice = "Saved \(saved.name)"; changed?()
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    // Unregisters the profile and deletes its key. The folder and its sessions
    // stay; Camp won't run them again.
    @discardableResult
    func remove(_ profile: ProviderProfile) async -> Bool {
        guard begin("Removing \(profile.name)…", focus: profile.profile) else { return false }
        defer { working = "" }
        do {
            _ = try await call("provider-remove", JSONSerialization.data(withJSONObject: ["profile": profile.profile]))
            profiles.removeAll { $0.profile == profile.profile }; candidates[profile.profile] = nil
            if selectedID == profile.profile { selectedID = profiles.first?.profile ?? "" }
            focus = ""; changed?()
            // A damaged record names no account Camp can trust; its key goes
            // with the other keys left without a profile.
            if profile.problem != nil { removeOrphanedKeys(profiles) }
            else {
                do { try keys.remove(account: profile.keyAccount); savedKeys.remove(profile.keyAccount) }
                catch { self.error = "Camp removed \(profile.name) but couldn't delete its key from the Keychain"; return false }
            }
            notice = "Removed \(profile.name). Its sessions stay in \(abbreviatedHome(profile.profile))"
            return true
        } catch { self.error = error.localizedDescription; return false }
    }

    private func list(_ profile: ProviderProfile, models: [String]?) async throws -> ProviderProfile? {
        var request: [String: Any] = ["profile": profile.profile]
        if let key = try storedKey(profile) { request["key"] = key; request["key_account"] = profile.keyAccount }
        if let models { request["models"] = models }
        let listed = try JSONDecoder().decode(Listed.self, from: await call("provider-models", JSONSerialization.data(withJSONObject: request)))
        candidates[listed.profile.profile] = listed.candidates
        upsert(listed.profile)
        return listed.profile
    }
    private func storedKey(_ profile: ProviderProfile) throws -> String? {
        let key = try keys.read(account: profile.keyAccount) ?? ""
        if key.isEmpty && profile.keyRequired { throw ModelProviderKeyMissing(profile: profile.profile, provider: profile.providerName) }
        return key.isEmpty ? nil : key
    }
    @discardableResult
    private func storeKey(_ key: String, for profile: ProviderProfile) -> Bool {
        do { try keys.save(key, account: profile.keyAccount, label: "Capybara Camp · \(profile.name)"); savedKeys.insert(profile.keyAccount); return true }
        catch { self.error = "Camp saved \(profile.name) but couldn't store its key in the Keychain. Replace the key to try again"; return false }
    }
    private func report(_ error: Error, _ profile: ProviderProfile) {
        if error is ModelProviderKeyMissing { self.error = "Add a key for \(profile.name) first"; replacingKey = profile.profile }
        else { self.error = error.localizedDescription }
    }
    private func begin(_ message: String, focus target: String) -> Bool {
        guard working.isEmpty else { return false }
        working = message; error = ""; detail = ""; notice = ""; ready = ""; focus = target
        return true
    }
    private func upsert(_ profile: ProviderProfile) {
        if let index = profiles.firstIndex(where: { $0.profile == profile.profile }) { profiles[index] = profile }
        else { profiles = (profiles + [profile]).sorted { $0.profile < $1.profile } }
    }
    static func count(_ models: Int) -> String { models == 1 ? "1 model" : "\(models) models" }
}
