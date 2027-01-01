import Foundation

@main
struct SpotifyLibraryTests {
    private static func signaled(_ semaphore: DispatchSemaphore) -> Bool {
        semaphore.wait(timeout: .now()) == .success
    }
    @MainActor static func main() async throws {
        precondition(SpotifyLibrarySecurity.validClientID(String(repeating: "a", count: 32)))
        for bad in ["", "secret", String(repeating: "g", count: 32), String(repeating: "a", count: 33)] {
            precondition(!SpotifyLibrarySecurity.validClientID(bad))
        }
        // RFC 7636 S256 test vector.
        precondition(SpotifyLibrarySecurity.challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        let first = try SpotifyLibrarySecurity.random()
        let second = try SpotifyLibrarySecurity.random()
        precondition(first.count == 43 && first != second && !first.contains("="))
        precondition(SpotifyLibrarySecurity.callback("/callback?state=correct&code=one", state: "correct")?.code == "one")
        precondition(SpotifyLibrarySecurity.callback("/callback?state=correct&error=access_denied", state: "correct")?.denied == true)
        for target in ["/callback?state=wrong&code=one", "/callback?code=one", "/callback?state=correct&state=correct&code=one", "/callback?state=correct&code=one&code=two", "/callback?state=correct&code=", "/other?state=correct&code=one", "https://evil.example/callback?state=correct&code=one"] {
            precondition(SpotifyLibrarySecurity.callback(target, state: "correct") == nil, "Reject callback: \(target)")
        }
        let encoded = String(data: SpotifyLibrarySecurity.form(["code": "a+b&c=d /", "state": "safe"]), encoding: .utf8)!
        precondition(encoded == "code=a%2Bb%26c%3Dd%20%2F&state=safe")
        precondition(SpotifyPlaylistID.isValid("0123456789abcdefghijkl"))
        for bad in ["", "spotify:playlist:123", "../etc", String(repeating: "a", count: 23), "123456789012345678901'"] { precondition(!SpotifyPlaylistID.isValid(bad)) }
        print("PASS: Spotify PKCE, random state, exact callback validation, form encoding and playlist ID validation")
        // No real credentials: simulate securityd waiting for a user prompt.
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let read = Task { @MainActor in
            try await SpotifyCredentialWorker.perform {
                precondition(!Thread.isMainThread)
                entered.signal()
                precondition(release.wait(timeout: .now() + 3) == .success)
                return "test-only"
            }
        }
        let deadline = Date().addingTimeInterval(2)
        while !signaled(entered) {
            precondition(Date() < deadline, "Credential worker did not start")
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        // This MainActor continuation must run while the worker remains blocked.
        try await Task.sleep(nanoseconds: 50_000_000)
        release.signal()
        let result = try await read.value
        precondition(result == "test-only")
        enum Expected: Error { case failure }
        do {
            let _: Bool = try await SpotifyCredentialWorker.perform { throw Expected.failure }
            preconditionFailure("Worker swallowed an error")
        } catch Expected.failure { }
        print("PASS: blocked credential work leaves MainActor responsive and propagates results/errors")
        try desktopDetection()
        try await accountFlows()
    }

    private static func desktopDetection() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("notchharbor-desktop-\(UUID().uuidString)")
        let users = root.appendingPathComponent("Users")
        let fm = FileManager.default
        try fm.createDirectory(at: users, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        precondition(SpotifyDesktopAccount.current(in: root.appendingPathComponent("missing")) == nil)
        precondition(SpotifyDesktopAccount.current(in: users) == nil)
        func touch(_ name: String, _ time: TimeInterval) throws {
            let url = users.appendingPathComponent(name)
            if !fm.fileExists(atPath: url.path) { try fm.createDirectory(at: url, withIntermediateDirectories: false) }
            try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: time)], ofItemAtPath: url.path)
        }
        try touch("alice-user", 1000)
        try touch("bob-user", 2000)
        try touch("unrelated", 9000)
        try touch("-user", 9000)
        fm.createFile(atPath: users.appendingPathComponent("file-user").path, contents: nil)
        try fm.createSymbolicLink(at: users.appendingPathComponent("link-user"), withDestinationURL: root)
        precondition(SpotifyDesktopAccount.current(in: users) == "bob")
        try touch("alice-user", 3000)
        precondition(SpotifyDesktopAccount.current(in: users) == "alice", "The most recently used account wins")
        print("PASS: Desktop account recognition uses only folder names and dates")
    }

    /// Offline stand-in for Spotify. Like the real service, a replaced renewal
    /// token stops working and accounts outside the allowlist get 403.
    @MainActor private final class FakeSpotify {
        var allowed: Set<String> = ["alice", "bob"]
        var browserUser = "alice"
        /// Developer apps whose owner lost Premium: everyone is refused.
        var unpaidClients: Set<String> = []
        var accessClient: [String: String] = [:]
        var lastClient: String?
        var renewal: [String: String] = [:]
        var access: [String: String] = [:]
        var counter = 0
        var renewals = 0
        var rejectAccessOnce = false
        var hold: CheckedContinuation<Void, Never>?
        var holdNextRenewal = false
        var opened: URL?
        private func issue(_ user: String) -> Data {
            counter += 1
            renewal = renewal.filter { $0.value != user }
            renewal["renew-\(counter)"] = user
            access["access-\(counter)"] = user
            return Data(#"{"access_token":"access-\#(counter)","expires_in":3600,"refresh_token":"renew-\#(counter)"}"#.utf8)
        }
        func send(_ request: URLRequest) async throws -> SpotifyReply {
            if request.url!.host == "accounts.spotify.com" {
                let form = Dictionary(uniqueKeysWithValues: String(data: request.httpBody!, encoding: .utf8)!.split(separator: "&").map { pair -> (String, String) in
                    let parts = pair.split(separator: "=", maxSplits: 1); return (String(parts[0]), String(parts[1]))
                })
                lastClient = form["client_id"]
                defer { accessClient["access-\(counter)"] = form["client_id"] }
                if form["grant_type"] == "authorization_code" { return SpotifyReply(status: 200, body: issue(browserUser)) }
                guard let user = renewal[form["refresh_token"]!] else { return SpotifyReply(status: 400, body: Data(#"{"error":"invalid_grant"}"#.utf8)) }
                renewals += 1
                let body = issue(user)
                if holdNextRenewal { holdNextRenewal = false; await withCheckedContinuation { hold = $0 } }
                return SpotifyReply(status: 200, body: body)
            }
            if rejectAccessOnce { rejectAccessOnce = false; return SpotifyReply(status: 401, body: Data()) }
            guard let user = access[request.value(forHTTPHeaderField: "Authorization")!.replacingOccurrences(of: "Bearer ", with: "")] else { return SpotifyReply(status: 401, body: Data()) }
            let bearer = request.value(forHTTPHeaderField: "Authorization")!.replacingOccurrences(of: "Bearer ", with: "")
            if unpaidClients.contains(accessClient[bearer] ?? "") { return SpotifyReply(status: 403, body: Data(#"{"error":{"status":403,"message":"Active premium subscription required for the owner of the app."}}"#.utf8)) }
            guard allowed.contains(user) else { return SpotifyReply(status: 403, body: Data("Check settings on https://developer.spotify.com/dashboard, the user may not be registered.".utf8)) }
            if request.url!.path == "/v1/me" { return SpotifyReply(status: 200, body: Data(#"{"id":"\#(user)","display_name":"\#(user.capitalized)"}"#.utf8)) }
            let id = String(repeating: user == "alice" ? "A" : "B", count: 22)
            return SpotifyReply(status: 200, body: Data(#"{"items":[{"id":"\#(id)","name":"\#(user) mix"},null],"next":null}"#.utf8))
        }
    }

    @MainActor private final class FakeKeychain {
        var items: [String: String] = [:]
        var quietReads = 0
        var promptedReads = 0
        var locked = false
        func vault(_ build: String) -> SpotifyVault {
            SpotifyVault(build: build, read: { @MainActor key, interactive in
                if interactive { self.promptedReads += 1 } else {
                    self.quietReads += 1
                    // macOS would prompt here; the app must never cause that.
                    precondition(key.hasSuffix("/" + build), "Quiet read of another build's item")
                    if self.locked { throw SpotifyVault.AccessDenied() }
                }
                return self.items[key]
            }, save: { @MainActor token, key in self.items[key] = token }, erase: { @MainActor key in self.items[key] = nil; return true })
        }
    }

    @MainActor private static func wait(_ what: String, _ library: SpotifyLibrary? = nil, _ done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20) // Only a failure waits this long.
        while !done() {
            precondition(Date() < deadline, "Timed out: \(what). \(library?.message ?? "")")
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }

    @MainActor private static func accountFlows() async throws {
        let suite = "notchharbor-account-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let client = String(repeating: "a", count: 32)
        let spotify = FakeSpotify()
        let keychain = FakeKeychain()
        var desktop: String? = "alice"
        func launch(_ build: String = "one") -> SpotifyLibrary {
            SpotifyLibrary(defaults: defaults, vault: keychain.vault(build), send: { try await spotify.send($0) },
                           desktopAccount: { desktop }, openURL: { spotify.opened = $0; return true })
        }
        func signIn(_ library: SpotifyLibrary) async throws {
            spotify.opened = nil
            library.connect()
            try await wait("browser opens", library) { spotify.opened != nil }
            let query = URLComponents(url: spotify.opened!, resolvingAgainstBaseURL: false)!.queryItems!
            precondition(query.contains(URLQueryItem(name: "show_dialog", value: "true")), "Sign-in must let the user pick the account")
            precondition(query.first { $0.name == "scope" }?.value == "playlist-read-private playlist-read-collaborative user-read-playback-state user-modify-playback-state", "Ask only to read and to start playback")
            let state = query.first { $0.name == "state" }!.value!
            _ = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:43829/callback?code=test&state=\(state)")!)
            try await wait("sign-in finishes") { !library.authorizing && !library.busy }
        }
        func names(_ library: SpotifyLibrary) -> [String] { library.playlists.map(\.name) }
        func key(_ user: String, _ build: String = "one") -> String { SpotifyAccount.vaultKey(client: client, id: user, build: build) }

        // First use: a Client ID once, then a single browser sign-in.
        var library = launch()
        library.appear()
        precondition(library.status == .needsClientID)
        library.clientID = "not-an-id"
        library.connect()
        precondition(!library.busy && spotify.opened == nil)
        library.clientID = client
        try await signIn(library)
        precondition(library.status == .ready && library.account?.name == "Alice" && names(library) == ["alice mix"])
        precondition(keychain.items.keys.sorted() == [key("alice")])

        // Regression: Spotify replaces the token on renewal. Every relaunch must
        // still restore silently, which fails if the replacement is not saved.
        for _ in 0..<5 {
            library = launch()
            library.appear()
            try await wait("silent restore") { !library.busy }
            precondition(library.status == .ready && names(library) == ["alice mix"], "Relaunch must not ask to sign in")
        }
        precondition(spotify.renewals == 5 && keychain.promptedReads == 0)
        precondition(spotify.renewal[keychain.items[key("alice")]!] == "alice", "Keychain must hold the live token")
        let reads = keychain.quietReads
        for _ in 0..<100 { library.disappear(); library.appear(); library.desktopChanged() }
        precondition(keychain.quietReads == reads && spotify.renewals == 5, "Reopening must be free")
        print("PASS: one sign-in survives relaunches and token replacement without prompts")

        // Spotify moves to an account that was never connected.
        desktop = "bob"
        library.disappear()
        library.desktopChanged()
        precondition(library.account?.id == "alice", "No work while hidden")
        library.appear()
        precondition(library.status == .needsSignIn && library.playlists.isEmpty && library.account == nil, "Never show another account's playlists")
        spotify.browserUser = "bob"
        try await signIn(library)
        precondition(names(library) == ["bob mix"])
        // From now on both are recognized with no sign-in at all.
        let signIns = spotify.opened
        for user in ["alice", "bob", "alice", "bob"] {
            desktop = user
            library.desktopChanged()
            try await wait("switch to \(user)") { !library.busy }
            precondition(library.account?.id == user && names(library) == ["\(user) mix"] && !library.differsFromDesktop)
        }
        library = launch()
        library.appear()
        try await wait("restore bob") { !library.busy }
        precondition(names(library) == ["bob mix"] && spotify.opened == signIns)
        desktop = nil
        library.appear()
        precondition(library.account?.id == "bob", "Without Spotify Desktop keep the last account")
        print("PASS: playlists follow the account Spotify Desktop is using")

        // Connecting another account early must not replace the current list.
        desktop = "bob"
        spotify.browserUser = "alice"
        try await signIn(library)
        try await wait("return to bob") { !library.busy }
        precondition(library.account?.id == "bob" && names(library) == ["bob mix"])
        // A different account chosen for an unknown one is honored, and labeled.
        desktop = "carol"
        library.appear()
        precondition(library.status == .needsSignIn)
        try await signIn(library)
        precondition(library.account?.id == "alice" && library.differsFromDesktop)
        library.appear()
        precondition(library.account?.id == "alice", "An explicit choice must not ask again")
        print("PASS: explicit account choices are kept and labeled")

        // Not on the developer app's allowlist: explain, then recover in place.
        desktop = "dave"
        spotify.browserUser = "dave"
        library.appear()
        try await signIn(library)
        precondition(library.status == .refused && library.message.contains("User Management") && library.playlists.isEmpty)
        for _ in 0..<100 { library.disappear(); library.appear() }
        precondition(library.status == .refused && !library.busy, "Instructions stay until something changes")
        let before = spotify.opened
        spotify.allowed.insert("dave")
        library.retry()
        try await wait("retry after allowlisting") { !library.busy }
        precondition(library.status == .ready && library.account?.id == "dave" && spotify.opened == before, "Try Again must not need a new sign-in")
        spotify.allowed.remove("dave")
        library.refresh()
        try await wait("refused refresh") { !library.busy }
        precondition(library.status == .refused && library.account?.id == "dave" && keychain.items[key("dave")] != nil, "A refusal keeps the sign-in")
        desktop = "bob"
        library.appear()
        try await wait("leave refused account") { !library.busy }
        precondition(library.status == .ready && names(library) == ["bob mix"])
        print("PASS: refused accounts explain the fix and recover without signing in again")
        try await replacingTheDeveloperApp()

        // An expired access token renews once, invisibly.
        spotify.rejectAccessOnce = true
        library.refresh()
        try await wait("401 recovery") { !library.busy }
        precondition(library.status == .ready && names(library) == ["bob mix"])
        // Sleep during renewal: the replacement token must still be saved.
        library = launch()
        spotify.holdNextRenewal = true
        library.appear()
        try await wait("renewal in flight") { spotify.hold != nil }
        library.cancel()
        precondition(!library.busy)
        spotify.hold?.resume()
        spotify.hold = nil
        try await wait("late token saved") { spotify.renewal[keychain.items[key("bob")]!] == "bob" }
        library.appear()
        try await wait("resume after sleep") { !library.busy }
        precondition(names(library) == ["bob mix"])
        print("PASS: expired access and sleep during renewal never lose the sign-in")

        // An update changes the ad-hoc signature: ask, never prompt by surprise.
        let quiet = keychain.quietReads
        library = launch("two")
        for _ in 0..<100 { library.appear(); library.refresh(); library.desktopChanged() }
        precondition(library.status == .needsUnlock && keychain.quietReads == quiet && keychain.promptedReads == 0)
        library.unlock()
        try await wait("unlock") { !library.busy && !library.playlists.isEmpty }
        precondition(keychain.promptedReads == 1 && keychain.items[key("bob")] == nil && keychain.items[key("bob", "two")] != nil)
        library = launch("two")
        library.appear()
        try await wait("quiet again after one unlock") { !library.busy }
        precondition(library.status == .ready && keychain.promptedReads == 1)
        // A locked Keychain is tried once per launch, not on every reopening.
        keychain.locked = true
        library = launch("two")
        let attempts = keychain.quietReads
        library.appear()
        try await wait("locked read") { !library.busy }
        for _ in 0..<100 { library.cancel(); library.appear(); library.refresh() }
        precondition(library.status == .needsUnlock && keychain.quietReads == attempts + 1)
        keychain.locked = false
        print("PASS: updates ask once; locked or foreign Keychain items never cause surprise prompts")

        // Revoked on Spotify's side, then disconnected here.
        library = launch("two")
        spotify.renewal = spotify.renewal.filter { $0.value != "bob" }
        library.appear()
        try await wait("revoked") { !library.busy && library.status == .needsSignIn }
        try await wait("dead token erased") { keychain.items[key("bob", "two")] == nil }
        spotify.browserUser = "bob"
        library.remember = false
        try await signIn(library)
        precondition(library.status == .ready && keychain.items[key("bob", "two")] == nil, "Session-only sign-in stays out of Keychain")
        library.remember = true
        try await signIn(library)
        precondition(keychain.items[key("bob", "two")] != nil)
        library.disconnect()
        try await wait("disconnect") { !library.busy }
        precondition(library.status == .needsSignIn && library.playlists.isEmpty && keychain.items[key("bob", "two")] == nil)
        print("PASS: revoked, session-only and disconnected accounts leave no saved token")
    }

    /// Regression: after a refusal, pasting a new Client ID and choosing Try
    /// Again kept using the old app, so the refusal never went away.
    @MainActor private static func replacingTheDeveloperApp() async throws {
        let suite = "notchharbor-client-tests-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let old = String(repeating: "1", count: 32), new = String(repeating: "2", count: 32)
        defaults.set(old, forKey: "harbor.spotifyClientID")
        let spotify = FakeSpotify(), keychain = FakeKeychain()
        spotify.unpaidClients = [old]
        let library = SpotifyLibrary(defaults: defaults, vault: keychain.vault("one"), send: { try await spotify.send($0) },
                                     desktopAccount: { "alice" }, openURL: { spotify.opened = $0; return true })
        func approve() async throws {
            try await wait("browser opens", library) { spotify.opened != nil }
            let query = URLComponents(url: spotify.opened!, resolvingAgainstBaseURL: false)!.queryItems!
            _ = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:43829/callback?code=test&state=\(query.first { $0.name == "state" }!.value!)")!)
            try await wait("sign-in finishes") { !library.authorizing && !library.busy }
        }
        library.appear()
        precondition(!library.hasNewClientID)
        library.connect()
        try await approve()
        precondition(library.status == .refused && library.message.contains("Premium") && !library.message.contains("User Management"), "Show Spotify's own reason")
        precondition(library.clientSummary == "1111…1111")
        for text in ["", "not an id", String(repeating: "z", count: 32), " \(old)\n"] {
            library.clientID = text
            precondition(!library.hasNewClientID, "Only a different, valid ID counts as new")
        }
        spotify.opened = nil
        library.clientID = " \(new)\n"
        precondition(library.hasNewClientID)
        library.retry()
        try await wait("browser opens for the new app", library) { spotify.opened != nil }
        library.cancel()
        precondition(library.status == .needsSignIn && library.hasNewClientID, "The old refusal must not hide a new app's messages")
        spotify.opened = nil
        library.retry()
        try await approve()
        precondition(spotify.lastClient == new && defaults.string(forKey: "harbor.spotifyClientID") == new, "Try Again must apply the new app")
        precondition(library.status == .ready && library.playlists.map(\.name) == ["alice mix"] && !library.hasNewClientID)
        print("PASS: a new Client ID takes effect, and refusals show Spotify's reason")
    }
}
