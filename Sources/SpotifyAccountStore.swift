import CryptoKit
import Foundation
import Security

/// A Spotify account the user connected once. Holds no secrets: the renewal
/// token lives in Keychain under `vaultKey`, or only in memory.
struct SpotifyAccount: Codable, Equatable, Identifiable {
    let id: String
    var name: String
    let client: String
    /// The build whose Keychain item holds the token; nil means this session only.
    var savedBy: String?

    var vaultKey: String? { savedBy.map { Self.vaultKey(client: client, id: id, build: $0) } }
    static func vaultKey(client: String, id: String, build: String) -> String { "\(client)/\(id)/\(build)" }
    static func isValidID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && !value.contains("/") && !value.unicodeScalars.contains { $0.value < 32 }
    }
}

/// Remembers connected accounts, and which one the user chose for a Desktop
/// account whose ID does not match any of them.
struct SpotifyAccountStore {
    private static let accountsKey = "harbor.spotifyAccounts"
    private static let linksKey = "harbor.spotifyAccountLinks"
    private static let lastKey = "harbor.spotifyLastAccount"
    let defaults: UserDefaults

    func accounts(client: String) -> [SpotifyAccount] { all.filter { $0.client == client } }
    var all: [SpotifyAccount] {
        guard let data = defaults.data(forKey: Self.accountsKey),
              let saved = try? JSONDecoder().decode([SpotifyAccount].self, from: data) else { return [] }
        return saved.filter { SpotifyAccount.isValidID($0.id) }
    }
    private func write(_ accounts: [SpotifyAccount]) {
        if let data = try? JSONEncoder().encode(accounts) { defaults.set(data, forKey: Self.accountsKey) }
    }
    func save(_ account: SpotifyAccount) {
        write(all.filter { $0.id != account.id || $0.client != account.client } + [account])
    }
    func remove(_ account: SpotifyAccount) {
        write(all.filter { $0.id != account.id || $0.client != account.client })
        defaults.set(links.filter { $0.value != account.id }, forKey: Self.linksKey)
        if defaults.string(forKey: Self.lastKey) == account.id { defaults.removeObject(forKey: Self.lastKey) }
    }

    private var links: [String: String] { defaults.dictionary(forKey: Self.linksKey) as? [String: String] ?? [:] }
    func choose(_ account: SpotifyAccount, desktop: String?) {
        defaults.set(account.id, forKey: Self.lastKey)
        guard let desktop else { return }
        var updated = links
        updated[desktop] = account.id == desktop ? nil : account.id
        defaults.set(updated, forKey: Self.linksKey)
    }

    /// The account whose playlists belong on screen, or nil when the Desktop
    /// account has never been connected. Never falls back to someone else's list.
    func match(desktop: String?, client: String) -> SpotifyAccount? {
        let known = accounts(client: client)
        guard let desktop else {
            let last = defaults.string(forKey: Self.lastKey)
            return known.first { $0.id == last } ?? known.last
        }
        return known.first { $0.id == desktop } ?? links[desktop].flatMap { id in known.first { $0.id == id } }
    }
}

/// Keychain can wait for securityd or user approval after unlock/re-signing.
/// Never perform these blocking calls on MainActor. Serialize mutations so a
/// disconnect queued after a token save cannot be overtaken by that save.
enum SpotifyCredentialWorker {
    private static let queue = DispatchQueue(label: "com.notchharbor.spotify-keychain", qos: .utility)
    static func perform<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do { continuation.resume(returning: try work()) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }
}

/// Renewal-token storage. macOS lets the build that saved an item read and
/// renew it without a prompt, but asks for the Mac password when a different
/// ad-hoc build tries. Every build therefore gets its own item, and only
/// `interactive` reads, which follow a click, may show that prompt.
struct SpotifyVault {
    struct AccessDenied: Error {}
    var build: String
    var read: (_ key: String, _ interactive: Bool) async throws -> String?
    var save: (_ token: String, _ key: String) async throws -> Void
    var erase: (_ key: String) async -> Bool

    static let live = SpotifyVault(
        build: currentBuild,
        read: { key, interactive in try await SpotifyCredentialWorker.perform { try readItem(key, interactive: interactive) } },
        save: { token, key in try await SpotifyCredentialWorker.perform { try saveItem(token, key) } },
        erase: { key in (try? await SpotifyCredentialWorker.perform { eraseItem(key) }) == true }
    )

    /// Identifies the code signature. An ad-hoc signature changes with every
    /// build; a real signing certificate keeps it stable across updates.
    static let currentBuild: String = {
        var code: SecCode?
        var file: SecStaticCode?
        var rule: SecRequirement?
        var text: CFString?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecCodeCopyStaticCode(code, [], &file) == errSecSuccess, let file,
              SecCodeCopyDesignatedRequirement(file, [], &rule) == errSecSuccess, let rule,
              SecRequirementCopyString(rule, [], &text) == errSecSuccess, let text else { return "unsigned" }
        return SHA256.hash(data: Data((text as String).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }()

    private static func query(_ key: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.notchharbor.spotify-library", kSecAttrAccount as String: key]
    }

    /// The login Keychain ignores the modern no-UI attributes, so this older
    /// process-wide switch is the only dependable guard. It is looked up at
    /// run time; if macOS ever drops it, quiet access is refused, not prompted.
    private static func quietly<T>(_ work: () throws -> T) throws -> T {
        typealias Switch = @convention(c) (DarwinBoolean) -> OSStatus
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SecKeychainSetUserInteractionAllowed") else { throw AccessDenied() }
        let allowPrompts = unsafeBitCast(symbol, to: Switch.self)
        guard allowPrompts(false) == errSecSuccess else { throw AccessDenied() }
        defer { _ = allowPrompts(true) }
        return try work()
    }

    private static func readItem(_ key: String, interactive: Bool) throws -> String? {
        var request = query(key)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let copy = { SecItemCopyMatching(request as CFDictionary, &result) }
        let status = interactive ? copy() : try quietly(copy)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw AccessDenied() }
        return data.isEmpty ? nil : String(data: data, encoding: .utf8)
    }
    private static func saveItem(_ token: String, _ key: String) throws {
        try quietly {
            let data = Data(token.utf8)
            let updated = SecItemUpdate(query(key) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if updated == errSecSuccess { return }
            guard updated == errSecItemNotFound else { throw AccessDenied() }
            var request = query(key)
            request[kSecValueData as String] = data
            request[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            guard SecItemAdd(request as CFDictionary, nil) == errSecSuccess else { throw AccessDenied() }
        }
    }
    /// Another build's item cannot be deleted, but its contents can be blanked,
    /// so an update never leaves a usable token behind.
    private static func eraseItem(_ key: String) -> Bool {
        let status = try? quietly { () -> OSStatus in
            let removed = SecItemDelete(query(key) as CFDictionary)
            if removed == errSecSuccess || removed == errSecItemNotFound { return errSecSuccess }
            return SecItemUpdate(query(key) as CFDictionary, [kSecValueData as String: Data()] as CFDictionary)
        }
        return status == errSecSuccess
    }
}
