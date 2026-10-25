import Foundation
import Security

// The model provider behind a Camp-managed Codex profile. The session and
// source provider stays "Codex": it names the harness, not the vendor.
struct ModelProviderBackend: Codable, Equatable, Hashable, Sendable {
    let preset: String
    let providerID: String
    let name: String
    var keyRequired: Bool { preset != "custom" }
    var providerName: String { ModelProviderPreset.named(preset)?.name ?? name }
    // The Keychain account the helper records as key_account.
    func keyAccount(root: String) -> String { providerID + "@" + root }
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
    static let all = [
        ModelProviderPreset(id: "venice", name: "Venice AI", shortName: "Venice AI", keyHint: "Create an API key in your Venice account settings"),
        ModelProviderPreset(id: "openrouter", name: "OpenRouter", shortName: "OpenRouter", keyHint: "Create an API key in your OpenRouter account"),
        ModelProviderPreset(id: "huggingface", name: "Hugging Face", shortName: "Hugging Face", keyHint: "Use a token with the Make calls to Inference Providers permission"),
        ModelProviderPreset(id: "custom", name: "Custom endpoint", shortName: "Custom", keyHint: "Optional for an endpoint on this Mac"),
    ]
    static func named(_ id: String) -> ModelProviderPreset? { all.first { $0.id == id } }
}

struct ModelProviderKeyMissing: LocalizedError, Equatable {
    let profile: String
    let provider: String
    var errorDescription: String? { "Add your \(provider) key in Settings > Model providers" }
}

protocol ModelProviderKeyStore: Sendable {
    func read(account: String) throws -> String?
    func contains(account: String) -> Bool
    func save(_ key: String, account: String, label: String) throws
    func remove(account: String) throws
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
            var insert = query; insert[kSecValueData] = data; insert[kSecAttrLabel] = label
            insert[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(insert as CFDictionary, nil) == errSecSuccess else { throw CampError.message("Camp couldn't save this key in the Keychain") }
        } else if status != errSecSuccess { throw CampError.message("Camp couldn't save this key in the Keychain") }
    }
    func remove(account: String) throws {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
        let status = SecItemDelete(query as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound { throw CampError.message("Camp couldn't delete this key from the Keychain") }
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
        let key = try store.read(account: backend.keyAccount(root: session.root)) ?? ""
        if key.isEmpty && backend.keyRequired { throw ModelProviderKeyMissing(profile: session.root, provider: backend.providerName) }
        return key.isEmpty ? nil : key
    }
}
