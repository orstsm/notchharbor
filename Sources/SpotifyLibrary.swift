import AppKit
import Combine
import CryptoKit
import Network
import Security

struct SpotifyPlaylist: Decodable, Identifiable {
    let id: String
    let name: String
}

enum SpotifyLibrarySecurity {
    static let redirect = "http://127.0.0.1:43829/callback"
    static func validClientID(_ value: String) -> Bool {
        value.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
    }
    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func challenge(_ verifier: String) -> String { base64URL(Data(SHA256.hash(data: Data(verifier.utf8)))) }
    static func random() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { throw LibraryError.message("Could not create a secure sign-in session.") }
        return base64URL(Data(bytes))
    }
    static func form(_ values: [String: String]) -> Data {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return Data(values.sorted { $0.key < $1.key }.map { "\($0.key.addingPercentEncoding(withAllowedCharacters: safe)!)=\($0.value.addingPercentEncoding(withAllowedCharacters: safe)!)" }.joined(separator: "&").utf8)
    }
    static func callback(_ target: String, state: String) -> (code: String?, denied: Bool)? {
        guard target.hasPrefix("/callback?"), target.utf8.count <= 8192,
              let parts = URLComponents(string: "http://127.0.0.1:43829" + target), parts.path == "/callback" else { return nil }
        let items = parts.queryItems ?? []
        guard items.filter({ $0.name == "state" }).count == 1,
              items.first(where: { $0.name == "state" })?.value == state else { return nil }
        if items.contains(where: { $0.name == "error" }) { return (nil, true) }
        guard items.filter({ $0.name == "code" }).count == 1,
              let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty, code.count <= 4096 else { return nil }
        return (code, false)
    }
}

private enum LibraryError: LocalizedError {
    case message(String)
    /// Spotify no longer accepts the saved sign-in; asking again cannot help.
    case signInAgain
    /// Sign-in worked, but Spotify blocks this account, or the whole app.
    case refused(String)
    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .signInAgain: return "Spotify ended this sign-in. Connect once more to bring your playlists back."
        case .refused(let advice): return advice
        }
    }
    /// Spotify explains a 403 in its body, as plain text or JSON. The known
    /// reasons need different fixes, so never collapse them into one guess.
    static func refusal(_ body: Data) -> LibraryError {
        struct Reply: Decodable { struct Problem: Decodable { let message: String }; let error: Problem }
        let raw = (try? JSONDecoder().decode(Reply.self, from: body))?.error.message ?? String(data: body.prefix(2048), encoding: .utf8) ?? ""
        let reason = String(raw.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ").prefix(200))
        if reason.localizedCaseInsensitiveContains("premium") {
            return .refused("Spotify says the owner of this developer app needs active Spotify Premium. After subscribing it can take a few hours to count.")
        }
        if reason.localizedCaseInsensitiveContains("registered") {
            return .refused("Spotify says this account isn’t on the developer app’s list. In the dashboard, open the app with the Client ID shown here → User Management, add this account’s exact email, then choose Try Again.")
        }
        let quoted = reason.isEmpty || reason.contains("<") ? "without giving a reason" : "and said: “\(reason)”"
        return .refused("Spotify refused access \(quoted). In the dashboard, check User Management and that the app owner’s Premium is active.")
    }
}

/// One bounded HTTPS exchange, injectable so account flows are testable offline.
struct SpotifyReply {
    var status: Int
    var retryAfter: String?
    var body: Data
}

enum SpotifyTransport {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
    static func send(_ request: URLRequest) async throws -> SpotifyReply {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = 25
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let response = response as? HTTPURLResponse else { throw LibraryError.message("Invalid Spotify response.") }
        guard response.expectedContentLength <= 1_000_000 else { throw LibraryError.message("Spotify response exceeded the safety limit.") }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < 1_000_000 else { throw LibraryError.message("Spotify response exceeded the safety limit.") }
            data.append(byte)
        }
        return SpotifyReply(status: response.statusCode, retryAfter: response.value(forHTTPHeaderField: "Retry-After"), body: data)
    }
}

enum SpotifyLibraryStatus: Equatable {
    /// No developer Client ID has been entered yet.
    case needsClientID
    /// The account Spotify is using has not been connected on this Mac.
    case needsSignIn
    /// Connected, but saved by an earlier build that macOS treats as another app.
    case needsUnlock
    /// Signed in, but Spotify will not serve this account.
    case refused
    case ready
}

/// Playlists for whichever account Spotify Desktop is using. Each account is
/// authorized once in the browser; after that it is restored without asking.
/// The sign-in listener is loopback-only, bounded and temporary. No cookies,
/// client secret or Spotify Desktop credentials are read.
@MainActor
final class SpotifyLibrary: ObservableObject {
    private struct Session {
        var refreshToken: String
        var accessToken: String?
        var expiresAt = Date.distantPast
        var playlists: [SpotifyPlaylist] = []
        var offset = 0
        var hasMore = false
        var triedAt = Date.distantPast
        var loaded = false
    }

    @Published var clientID: String
    @Published var remember: Bool { didSet { defaults.set(remember, forKey: "harbor.spotifyRemember") } }
    @Published private(set) var status: SpotifyLibraryStatus = .needsSignIn
    @Published private(set) var account: SpotifyAccount?
    @Published private(set) var playlists: [SpotifyPlaylist] = []
    @Published private(set) var hasMore = false
    @Published private(set) var busy = false
    @Published private(set) var authorizing = false
    @Published private(set) var message = ""
    /// The list on screen belongs to a different account than Spotify Desktop's.
    @Published private(set) var differsFromDesktop = false

    private let defaults: UserDefaults
    private let store: SpotifyAccountStore
    private let vault: SpotifyVault
    private let send: (URLRequest) async throws -> SpotifyReply
    private let desktopAccount: () -> String?
    private let openURL: (URL) -> Bool
    /// The songs inside the playlists, and where playback is among them.
    private(set) lazy var songs = SpotifySongBrowser(settle: songSettle, isListed: { [weak self] id in self?.playlists.contains { $0.id == id } == true },
                                                     fetch: { [weak self] path in
        guard let self else { throw CancellationError() }
        return try await self.content(path)
    }, command: { [weak self] path, body in
        guard let self else { throw CancellationError() }
        return try await self.content(path, put: body)
    }, onlyComputerIsThisMac: { [weak self] in
        self?.differsFromDesktop == false && !NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client").isEmpty
    })
    private let songSettle: TimeInterval
    private var storedClient: String { defaults.string(forKey: "harbor.spotifyClientID") ?? "" }
    private var enteredClient: String { clientID.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// The Client ID box holds a different app than the one in use. Only signing
    /// in again applies it; retrying would quietly keep using the old app.
    var hasNewClientID: Bool { enteredClient != storedClient && SpotifyLibrarySecurity.validClientID(enteredClient) }
    /// Enough of the Client ID in use to compare it with the dashboard.
    var clientSummary: String { storedClient.isEmpty ? "" : "\(storedClient.prefix(4))…\(storedClient.suffix(4))" }

    private var sessions: [String: Session] = [:]
    /// Signed in, but Spotify refused to say who it is. Kept for Try Again.
    private var unidentified: Session?
    private var unidentifiedDesktop: String?
    private var unreadable = Set<String>()
    private var renewals: [String: Task<String, Error>] = [:]
    private var visible = false
    private var retryAfter = Date.distantPast

    private var listener: NWListener?
    private var connections: [UUID: NWConnection] = [:]
    private var operation: Task<Void, Never>?
    private var authTimeout: Task<Void, Never>?
    private var generation = 0
    private var verifier = ""
    private var state = ""

    init(defaults: UserDefaults = .standard,
         vault: SpotifyVault = .live,
         send: @escaping (URLRequest) async throws -> SpotifyReply = SpotifyTransport.send,
         desktopAccount: @escaping () -> String? = { SpotifyDesktopAccount.current() },
         openURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
         songSettle: TimeInterval = 1) {
        self.songSettle = songSettle
        self.defaults = defaults
        self.store = SpotifyAccountStore(defaults: defaults)
        self.vault = vault
        self.send = send
        self.desktopAccount = desktopAccount
        self.openURL = openURL
        clientID = defaults.string(forKey: "harbor.spotifyClientID") ?? ""
        remember = defaults.object(forKey: "harbor.spotifyRemember") as? Bool ?? true
    }

    // MARK: Following Spotify Desktop

    func appear() {
        visible = true
        followDesktop()
        if let account, status == .ready, sessions[account.id]?.loaded == true { songs.resume() }
    }
    func disappear() {
        visible = false
        songs.pause()
    }

    /// Spotify launched, quit or changed playback: the cheapest moments to notice
    /// an account change. Nothing is checked while the playlists are off screen.
    func desktopChanged() { if visible { followDesktop() } }

    private func followDesktop() {
        guard !authorizing else { return }
        guard SpotifyLibrarySecurity.validClientID(storedClient) else { status = .needsClientID; return }
        let desktop = desktopAccount()
        let match = store.match(desktop: desktop, client: storedClient)
        // A refused sign-in has no known owner yet. Leave its instructions up
        // until Spotify moves to an account that does work.
        if unidentified != nil {
            guard desktop != unidentifiedDesktop, match != nil else { return }
            unidentified = nil
        }
        if match?.id != account?.id { show(match) }
        differsFromDesktop = account != nil && desktop != nil && account?.id != desktop
        guard let account else {
            status = .needsSignIn
            message = store.accounts(client: storedClient).isEmpty ? "" : "Spotify is using an account you haven’t connected yet."
            return
        }
        guard !busy, status != .needsUnlock else { return }
        guard let session = sessions[account.id] else { restore(account); return }
        if Date().timeIntervalSince(session.triedAt) > (session.loaded ? 300 : 60) { load(reset: true) }
    }

    private func show(_ next: SpotifyAccount?) {
        cancel()
        account = next
        songs.reset()
        message = ""
        status = next == nil ? .needsSignIn : .ready
        publish()
    }
    private func publish() {
        let session = account.flatMap { sessions[$0.id] }
        playlists = session?.playlists ?? []
        hasMore = session?.hasMore ?? false
    }

    /// Reads this build's own saved sign-in, which macOS allows without a prompt.
    /// A failure is remembered, so opening Music never repeats it.
    private func restore(_ account: SpotifyAccount) {
        guard account.savedBy != nil else {
            status = .needsSignIn
            message = "This account isn’t saved on this Mac. Connect again to see its playlists."
            return
        }
        guard account.savedBy == vault.build, !unreadable.contains(account.id) else {
            status = .needsUnlock
            message = "NotchHarbor was updated, so macOS needs you to confirm once."
            return
        }
        read(account, interactive: false)
    }

    /// Only ever called from a click: macOS may ask for the Mac password.
    func unlock() {
        guard !busy, let account, account.savedBy != nil else { return }
        message = "Approve the macOS prompt, or choose Deny and sign in again."
        read(account, interactive: true)
    }

    private func read(_ account: SpotifyAccount, interactive: Bool) {
        guard let key = account.vaultKey else { return }
        busy = true
        let token = generation
        operation = Task { [weak self] in
            guard let self else { return }
            let result: Result<String?, Error>
            do { result = .success(try await self.vault.read(key, interactive)) } catch { result = .failure(error) }
            guard self.generation == token, !Task.isCancelled else { return }
            self.busy = false
            switch result {
            case .success(let saved?):
                self.sessions[account.id] = Session(refreshToken: saved)
                self.unreadable.remove(account.id)
                self.status = .ready
                if account.savedBy != self.vault.build {
                    await self.persist(account.id, always: true)
                    guard self.generation == token, !Task.isCancelled else { return }
                }
                self.load(reset: true)
            case .success(nil):
                self.forget(account, LibraryError.signInAgain.localizedDescription)
            case .failure:
                self.unreadable.insert(account.id)
                self.status = .needsUnlock
                self.message = interactive ? "macOS did not unlock the saved sign-in. Signing in again works too, and needs no Mac password."
                    : "macOS needs you to confirm once before NotchHarbor can use the saved sign-in."
            }
        }
    }

    /// Drops a sign-in that no longer works, keeping the account recognizable.
    private func forget(_ old: SpotifyAccount, _ text: String) {
        sessions[old.id] = nil
        if let key = old.vaultKey { Task { _ = await vault.erase(key) } }
        store.remove(old)
        if account?.id == old.id { account = nil; songs.reset(); publish() }
        status = .needsSignIn
        message = text
    }

    // MARK: Signing in

    /// Always shows Spotify's approval page, which names the account and offers
    /// "Not you?". Otherwise the browser silently reuses its last account.
    func connect() {
        guard !busy else { return }
        let client = enteredClient
        guard SpotifyLibrarySecurity.validClientID(client) else { message = "Enter the 32-character Client ID from your Spotify developer app—not its secret."; return }
        cancel()
        if hasNewClientID && status == .refused { // That refusal was about the old app.
            unidentified = nil
            status = .needsSignIn
        }
        do {
            verifier = try SpotifyLibrarySecurity.random()
            state = try SpotifyLibrarySecurity.random()
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 43829)
            let server = try NWListener(using: parameters)
            listener = server
            busy = true
            authorizing = true
            message = "Finish signing in in your browser. Use the same account as the Spotify app."
            let token = generation
            server.stateUpdateHandler = { [weak self] status in
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    switch status {
                    case .ready:
                        var url = URLComponents(string: "https://accounts.spotify.com/authorize")!
                        url.queryItems = [URLQueryItem(name: "client_id", value: client), URLQueryItem(name: "response_type", value: "code"),
                            URLQueryItem(name: "redirect_uri", value: SpotifyLibrarySecurity.redirect), URLQueryItem(name: "state", value: self.state),
                            URLQueryItem(name: "code_challenge_method", value: "S256"), URLQueryItem(name: "code_challenge", value: SpotifyLibrarySecurity.challenge(self.verifier)),
                            URLQueryItem(name: "scope", value: "playlist-read-private playlist-read-collaborative user-read-playback-state user-modify-playback-state"),
                            URLQueryItem(name: "show_dialog", value: "true")]
                        if !self.openURL(url.url!) { self.fail("Could not open your browser. Try again.") }
                    case .failed: self.fail("Could not start local Spotify sign-in. Port 43829 may be in use; try again after closing another sign-in window.")
                    default: break
                    }
                }
            }
            server.newConnectionHandler = { [weak self] connection in
                Task { @MainActor in
                    guard let self, self.generation == token, self.authorizing, self.connections.count < 4 else { connection.cancel(); return }
                    let id = UUID()
                    self.connections[id] = connection
                    connection.start(queue: .main)
                    self.receive(connection, id: id, data: Data(), token: token, client: client)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                        self?.connections.removeValue(forKey: id)?.cancel()
                    }
                }
            }
            server.start(queue: .main)
            authTimeout = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 300_000_000_000)
                guard !Task.isCancelled, let self, self.generation == token else { return }
                self.fail("Spotify sign-in timed out. Connect again when ready.")
            }
        } catch { fail("Could not start secure Spotify sign-in.") }
    }

    private func receive(_ connection: NWConnection, id: UUID, data: Data, token: Int, client: String) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] chunk, _, complete, error in
            Task { @MainActor in
                guard let self, self.generation == token, self.authorizing else { connection.cancel(); return }
                var bytes = data
                if let chunk { bytes.append(chunk) }
                guard bytes.count <= 8192, error == nil else { self.connections.removeValue(forKey: id)?.cancel(); return }
                guard let request = String(data: bytes, encoding: .utf8), request.contains("\r\n\r\n") else {
                    if complete { self.connections.removeValue(forKey: id)?.cancel() }
                    else { self.receive(connection, id: id, data: bytes, token: token, client: client) }
                    return
                }
                let line = request.components(separatedBy: "\r\n")[0].split(separator: " ")
                let callback = line.count == 3 && line[0] == "GET" ? SpotifyLibrarySecurity.callback(String(line[1]), state: self.state) : nil
                let body = callback == nil ? "Invalid sign-in callback. Return to NotchHarbor." : "Return to NotchHarbor to finish. You can close this tab."
                let response = "HTTP/1.1 \(callback == nil ? "400 Bad Request" : "200 OK")\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nContent-Security-Policy: default-src 'none'\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
                self.connections.removeValue(forKey: id)
                connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
                guard let callback else { return }
                self.closeListener()
                self.authorizing = false
                if callback.denied { self.fail("Spotify library access was not granted."); return }
                guard let code = callback.code else { return }
                let verifier = self.verifier
                self.verifier = ""
                self.state = ""
                self.message = "Connecting…"
                self.operation = Task { [weak self] in
                    guard let self else { return }
                    do {
                        let reply = try await self.token(["grant_type": "authorization_code", "code": code, "redirect_uri": SpotifyLibrarySecurity.redirect, "client_id": client, "code_verifier": verifier])
                        guard self.generation == token, !Task.isCancelled else { return }
                        guard let renewal = reply.refresh_token, !renewal.isEmpty else { throw LibraryError.message("Spotify did not grant renewable library access. Connect again.") }
                        // The exchange proves the Client ID works, so keep it even if
                        // this particular account is then refused.
                        if client != self.storedClient { self.sessions.removeAll() } // Sign-ins belong to one app.
                        self.defaults.set(client, forKey: "harbor.spotifyClientID")
                        self.defaults.removeObject(forKey: "harbor.spotifyLibraryConnected") // Pre-account setting.
                        self.clientID = client
                        await self.identify(Session(refreshToken: renewal, accessToken: reply.access_token, expiresAt: reply.expiry), generation: token)
                    } catch { if self.generation == token && !Task.isCancelled { self.fail(error.localizedDescription) } }
                }
            }
        }
    }

    /// Asks Spotify whose sign-in this is, then files it under that account.
    private func identify(_ session: Session, generation token: Int) async {
        busy = true
        do {
            guard let access = session.accessToken else { throw LibraryError.signInAgain }
            struct Profile: Decodable { let id: String; let display_name: String? }
            let reply = try await request("me", access: access)
            guard generation == token, !Task.isCancelled else { return }
            if reply.status == 401 { throw LibraryError.signInAgain }
            let profile = try JSONDecoder().decode(Profile.self, from: try accepted(reply))
            guard SpotifyAccount.isValidID(profile.id) else { throw LibraryError.message("Spotify returned an unusable account. Connect again.") }
            let client = storedClient
            let previous = store.accounts(client: client).first { $0.id == profile.id }
            let name = String((profile.display_name ?? "").prefix(128))
            let current = SpotifyAccount(id: profile.id, name: name.isEmpty ? "Spotify account" : name, client: client, savedBy: nil)
            unidentified = nil
            unreadable.remove(current.id)
            sessions[current.id] = session
            store.save(current)
            let desktop = desktopAccount()
            store.choose(current, desktop: desktop)
            account = current
            songs.reset() // This sign-in may allow more than the last one.
            differsFromDesktop = desktop != nil && desktop != current.id
            status = .ready
            publish()
            if remember { await persist(current.id, always: true) }
            // Retire copies left by earlier builds and other developer apps.
            var stale = [client]
            if let key = previous?.vaultKey, previous?.savedBy != vault.build || !remember { stale.append(key) }
            for other in store.all where other.client != client {
                if let key = other.vaultKey { stale.append(key) }
                store.remove(other)
            }
            for key in stale { _ = await vault.erase(key) }
            guard generation == token, !Task.isCancelled else { return }
            busy = false
            // Connected ahead of time: the list still follows Spotify Desktop.
            if let shown = store.match(desktop: desktop, client: client), shown.id != current.id {
                show(shown)
                differsFromDesktop = false
                message = "\(current.name) is connected. Its playlists appear when Spotify uses that account."
                if sessions[shown.id] == nil { restore(shown) }
                return
            }
            load(reset: true)
        } catch {
            guard generation == token, !Task.isCancelled else { return }
            busy = false
            if case LibraryError.refused = error {
                unidentified = session
                unidentifiedDesktop = desktopAccount()
                account = nil
                publish()
                status = .refused
            } else { unidentified = nil }
            message = text(for: error)
        }
    }

    func cancel() {
        generation += 1
        operation?.cancel()
        operation = nil
        closeListener()
        if busy {
            // Interrupted by sleep or an account change: retry on the next look.
            message = ""
            if let account { sessions[account.id]?.triedAt = .distantPast }
        }
        busy = false
        authorizing = false
        verifier = ""
        state = ""
    }
    private func closeListener() {
        listener?.cancel()
        listener = nil
        authTimeout?.cancel()
        authTimeout = nil
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
    }
    private func fail(_ text: String) { cancel(); message = text }

    func disconnect() {
        guard !busy, let old = account else { return }
        cancel()
        sessions[old.id] = nil
        store.remove(old)
        show(nil)
        guard let key = old.vaultKey else { message = "Disconnected. You can also remove access on your Spotify account’s Apps page."; return }
        busy = true
        let token = generation
        operation = Task { [weak self] in
            guard let self else { return }
            let erased = await self.vault.erase(key)
            guard self.generation == token else { return }
            self.busy = false
            self.message = erased ? "Disconnected. You can also remove access on your Spotify account’s Apps page."
                : "Disconnected here, but macOS kept the saved sign-in. Remove access on your Spotify account’s Apps page to cancel it."
        }
    }

    // MARK: Playlists

    func retry() {
        guard !busy else { return }
        if hasNewClientID { connect(); return }
        guard let session = unidentified else { status = account == nil ? .needsSignIn : .ready; refresh(); return }
        cancel()
        busy = true
        message = "Checking again…"
        let token = generation
        operation = Task { [weak self] in await self?.identify(session, generation: token) }
    }
    func refresh() {
        if let account, sessions[account.id] == nil, status == .ready { restore(account) } else { load(reset: true) }
    }
    func loadMore() { if hasMore { load(reset: false) } }

    private func load(reset: Bool) {
        guard !busy, let account, let start = sessions[account.id] else { return }
        guard Date() >= retryAfter else { message = "Spotify requested a short wait before refreshing again."; return }
        let id = account.id
        sessions[id]?.triedAt = Date()
        busy = true
        if start.playlists.isEmpty { message = "Loading playlists…" }
        let token = generation
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                var index = reset ? 0 : start.offset
                var collected = reset ? [] : start.playlists
                // Bounded on-demand batches. Larger libraries continue on scroll;
                // never truncate silently or run a background polling loop.
                var more = true
                for _ in 0..<4 {
                    let data = try await self.authorized("me/playlists?limit=50&offset=\(index)", id: id)
                    struct Page: Decodable { let items: [SpotifyPlaylist?]; let next: String? }
                    let page = try JSONDecoder().decode(Page.self, from: data)
                    guard self.generation == token, !Task.isCancelled else { return }
                    var ids = Set(collected.map(\.id))
                    for playlist in page.items.compactMap({ $0 }) where SpotifyPlaylistID.isValid(playlist.id) && ids.insert(playlist.id).inserted {
                        collected.append(SpotifyPlaylist(id: playlist.id, name: String(playlist.name.prefix(512))))
                    }
                    index += page.items.count
                    more = page.next != nil && !page.items.isEmpty && index < 100_000
                    if !more { break }
                }
                self.sessions[id]?.playlists = collected
                self.sessions[id]?.offset = index
                self.sessions[id]?.hasMore = more
                self.sessions[id]?.loaded = true
                self.busy = false
                self.status = .ready
                self.message = collected.isEmpty ? "No playlists returned by Spotify." : ""
                self.publish()
                if self.visible { self.songs.resume() }
            } catch {
                guard self.generation == token, !Task.isCancelled else { return }
                self.busy = false
                switch error {
                case LibraryError.signInAgain: self.forget(account, self.text(for: error))
                case LibraryError.refused:
                    self.status = .refused
                    self.message = self.text(for: error)
                default: self.message = self.text(for: error)
                }
            }
        }
    }

    private func text(for error: Error) -> String {
        (error as? LibraryError)?.localizedDescription ?? "Could not reach Spotify. Check your connection and retry."
    }

    /// An expired access token is renewed once; a second rejection means the
    /// user has to sign in again.
    private func authorized(_ path: String, id: String) async throws -> Data { try accepted(try await reply(path, id: id)) }
    private func reply(_ path: String, id: String, put body: Data? = nil) async throws -> SpotifyReply {
        var reply = try await request(path, access: try await access(id, renew: false), put: body)
        if reply.status == 401 { reply = try await request(path, access: try await access(id, renew: true), put: body) }
        if reply.status == 401 { throw LibraryError.signInAgain }
        return reply
    }
    /// For the song browser, which explains most refusals in place. Rate limits
    /// are shared with the playlist list.
    private func content(_ path: String, put body: Data? = nil) async throws -> SpotifyReply {
        guard let account, status == .ready, sessions[account.id] != nil, Date() >= retryAfter else { throw LibraryError.message("Spotify is not ready.") }
        let reply = try await reply(path, id: account.id, put: body)
        if reply.status == 429 { _ = try accepted(reply) }
        return reply
    }

    /// Spotify can replace the renewal token each time it is used, and the old
    /// one then stops working. One shared renewal per account runs to completion
    /// and is saved at once, even if the panel closes or the Mac is going to sleep.
    private func access(_ id: String, renew: Bool) async throws -> String {
        if let running = renewals[id] { return try await running.value }
        guard let session = sessions[id] else { throw LibraryError.signInAgain }
        if !renew, let token = session.accessToken, session.expiresAt > Date().addingTimeInterval(60) { return token }
        let client = storedClient
        let task = Task { @MainActor [self] () throws -> String in
            defer { renewals[id] = nil }
            let reply = try await token(["grant_type": "refresh_token", "refresh_token": session.refreshToken, "client_id": client])
            guard sessions[id] != nil else { throw CancellationError() }
            sessions[id]?.accessToken = reply.access_token
            sessions[id]?.expiresAt = reply.expiry
            if let rotated = reply.refresh_token, !rotated.isEmpty, rotated != session.refreshToken {
                sessions[id]?.refreshToken = rotated
                await persist(id, always: false)
            }
            return reply.access_token
        }
        renewals[id] = task
        return try await task.value
    }

    /// Saves under this build, then retires whatever an earlier build left.
    private func persist(_ id: String, always: Bool) async {
        guard let session = sessions[id], var owner = store.accounts(client: storedClient).first(where: { $0.id == id }),
              always || owner.savedBy != nil else { return }
        let old = owner.vaultKey
        let key = SpotifyAccount.vaultKey(client: owner.client, id: id, build: vault.build)
        do { try await vault.save(session.refreshToken, key) } catch {
            NSLog("NotchHarbor could not save the Spotify sign-in; it lasts until the app quits.")
            return
        }
        guard sessions[id] != nil else { _ = await vault.erase(key); return } // Disconnected meanwhile.
        owner.savedBy = vault.build
        store.save(owner)
        if account?.id == id { account = owner }
        if let old, old != key { _ = await vault.erase(old) }
    }

    // MARK: Requests

    private struct TokenReply: Decodable {
        let access_token: String
        let expires_in: Double
        let refresh_token: String?
        var expiry: Date { Date().addingTimeInterval(min(86400, max(0, expires_in))) }
    }
    private func token(_ values: [String: String]) async throws -> TokenReply {
        var request = URLRequest(url: URL(string: "https://accounts.spotify.com/api/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = SpotifyLibrarySecurity.form(values)
        let reply = try await send(request)
        if reply.status == 400 || reply.status == 401 {
            struct Problem: Decodable { let error: String }
            let problem = (try? JSONDecoder().decode(Problem.self, from: reply.body))?.error
            if problem == "invalid_grant" { throw LibraryError.signInAgain }
            throw LibraryError.message("Spotify rejected the developer app. Check its Client ID and redirect address under Developer app.")
        }
        let decoded = try JSONDecoder().decode(TokenReply.self, from: try accepted(reply))
        guard !decoded.access_token.isEmpty else { throw LibraryError.message("Spotify returned invalid access. Connect again.") }
        return decoded
    }
    private func request(_ path: String, access: String, put body: Data? = nil) async throws -> SpotifyReply {
        var request = URLRequest(url: URL(string: "https://api.spotify.com/v1/\(path)")!)
        request.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "PUT"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.timeoutInterval = 6 // A click should not wait long for the fallback.
        }
        return try await send(request)
    }
    private func accepted(_ reply: SpotifyReply) throws -> Data {
        switch reply.status {
        case 200: return reply.body
        case 403: throw LibraryError.refusal(reply.body)
        case 429:
            let seconds = Double(reply.retryAfter ?? "") ?? 60
            retryAfter = Date().addingTimeInterval(min(86400, max(1, seconds)))
            throw LibraryError.message("Spotify's rate limit was reached. Please wait before refreshing.")
        default: throw LibraryError.message("Spotify is unavailable. Please retry later.")
        }
    }
}
