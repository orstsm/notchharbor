import Foundation

@main struct SpotifySongsTests {
    @MainActor private final class FakePlayer {
        static func id(_ letter: String, _ n: Int = 0) -> String { letter + String(repeating: "0", count: 21 - String(n).count) + String(n) }
        static let long = id("L"), short = id("S"), editorial = id("E"), unlisted = id("U")
        static func song(_ list: String, _ n: Int) -> SpotifySong { SpotifySong(uri: "spotify:track:\(id(String(list.prefix(1)).lowercased(), n))", title: "\(list.prefix(1)) song \(n)", artist: "Main, Guest") }
        let sizes = [long: 250, short: 3, unlisted: 2]
        var context: String? = long
        var playing = song(long, 130)
        var queue: [SpotifySong] = []
        var allowed = true
        /// How many player replies still describe the song before.
        var stale = 0
        var requests: [String] = []
        var devices = #"{"id":"mac1","name":"My Mac","type":"Computer"}"#
        var playReplies: [(Int, String)] = []
        var plays: [(path: String, body: String)] = []
        var offline = false
        func command(_ path: String, _ body: Data) async throws -> SpotifyReply {
            if offline { throw URLError(.timedOut) }
            plays.append((path, String(data: body, encoding: .utf8)!.replacingOccurrences(of: "\\/", with: "/")))
            let reply = playReplies.isEmpty ? (204, "") : playReplies.removeFirst()
            return SpotifyReply(status: reply.0, body: Data(reply.1.utf8))
        }
        private func json(_ song: SpotifySong) -> String { #"{"uri":"\#(song.uri)","name":"\#(song.title)","artists":[{"name":"Main"},{"name":"Guest"}]}"# }
        func fetch(_ path: String) async throws -> SpotifyReply {
            requests.append(path)
            func ok(_ text: String) -> SpotifyReply { SpotifyReply(status: 200, body: Data(text.utf8)) }
            if path.hasPrefix("me/player") {
                guard allowed else { return SpotifyReply(status: 403, body: Data("Insufficient client scope".utf8)) }
                if path == "me/player/devices" { return ok(#"{"devices":[\#(devices)]}"#) }
                if path == "me/player/queue" { return ok(#"{"queue":[\#(queue.map(json).joined(separator: ","))]}"#) }
                var song = playing
                if stale > 0 { stale -= 1; song = Self.song("old", 1) }
                return ok(#"{"context":\#(context.map { #"{"uri":"spotify:playlist:\#($0)"}"# } ?? "null"),"item":\#(json(song))}"#)
            }
            let id = String(path.split(separator: "/")[1].prefix(22))
            if path.contains("?fields=name") { return ok(#"{"name":"Friend's mix"}"#) }
            guard let size = sizes[id] else { return SpotifyReply(status: 404, body: Data()) }
            precondition(URL(string: "https://api.spotify.com/v1/\(path)") != nil)
            let offset = Int(path.components(separatedBy: "offset=")[1].split(separator: "&")[0])!
            let rows = (offset..<min(size, offset + 100)).map { #"{"item":\#(json(Self.song(id, $0)))}"# }
            return ok(#"{"items":[\#(rows.joined(separator: ","))],"next":\#(offset + 100 < size ? "\"more\"" : "null")}"#)
        }
    }

    @MainActor private static func wait(_ what: String, _ done: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while !done() {
            precondition(Date() < deadline, "Timed out: \(what)")
            try await Task.sleep(nanoseconds: 2_000_000)
        }
    }
    /// Spotify Desktop names only the first artist.
    private static func snapshot(_ song: SpotifySong, shuffle: Bool = false) -> SpotifySnapshot {
        SpotifySnapshot(title: song.title, artist: "Main", album: "", artwork: "", playing: true, duration: 200, position: 1, volume: 50,
                        shuffle: shuffle, repeating: false, canShuffle: true, canRepeat: true, uri: song.uri)
    }

    @MainActor static func main() async throws {
        let id = FakePlayer.long
        let uri = "spotify:track:\(id)"
        precondition(SpotifyCommand.song(uri, playlist: id).script == "s.playTrack('\(uri)', {inContext: 'spotify:playlist:\(id)'});")
        for bad in ["", "spotify:track:'); boom('", "spotify:local:a:b:c:1", "spotify:album:\(id)", uri + ":x", "x" + uri] {
            precondition(SpotifyCommand.song(bad, playlist: id).script.isEmpty && !SpotifySongURI.isValid(bad), "Only Spotify IDs may reach a script")
        }
        precondition(SpotifyCommand.song(uri, playlist: "';boom()").script.isEmpty)
        precondition(SpotifySongBrowser.playlistID("spotify:playlist:\(id)") == id && SpotifySongBrowser.playlistID("spotify:user:me:playlist:\(id)") == id)
        precondition(SpotifySongBrowser.playlistID("spotify:album:\(id)") == nil && SpotifySongBrowser.playlistID(nil) == nil && SpotifySongBrowser.playlistID("spotify:playlist:bad") == nil)
        print("PASS: only validated Spotify IDs can start a song")

        let player = FakePlayer()
        var spotifyIsOpen = true
        func browser() -> SpotifySongBrowser {
            SpotifySongBrowser(settle: 0.01, isListed: { $0 != FakePlayer.unlisted }, fetch: { try await player.fetch($0) },
                               command: { try await player.command($0, $1) }, onlyComputerIsThisMac: { spotifyIsOpen }, computerName: { "My Mac" })
        }
        func track(_ n: Int) -> SpotifySong { FakePlayer.song(FakePlayer.long, n) }

        // Hidden: no requests, however often the song changes.
        var songs = browser()
        for n in 0..<100 { songs.observe(snapshot(track(n))) }
        try await Task.sleep(nanoseconds: 30_000_000)
        precondition(player.requests.isEmpty, "Nothing is requested while Music is closed")

        // Opening Music reveals the playing playlist at the current song.
        player.queue = [track(131), track(132)]
        songs.observe(snapshot(track(130)))
        songs.resume()
        try await wait("playing playlist opens") { songs.playback?.upNext.isEmpty == false && songs.lists[FakePlayer.long]?.loading == false }
        precondition(songs.open == FakePlayer.long && songs.playlistPlaying == FakePlayer.long)
        precondition(songs.position(in: songs.lists[FakePlayer.long]!.songs) == 130 && songs.lists[FakePlayer.long]!.songs.count == 200, "Load only as far as the current song")
        precondition(songs.next == track(131) && songs.previous == track(129))
        let settled = player.requests.count
        for _ in 0..<100 { songs.pause(); songs.resume(); songs.observe(snapshot(track(130))) }
        try await Task.sleep(nanoseconds: 30_000_000)
        precondition(player.requests.count == settled, "Reopening with the same song must be free")
        songs.loadMore(FakePlayer.long)
        try await wait("rest of the playlist") { songs.lists[FakePlayer.long]!.songs.count == 250 && !songs.lists[FakePlayer.long]!.loading }
        precondition(!songs.lists[FakePlayer.long]!.hasMore)
        print("PASS: the playing playlist opens at the current song, with the songs around it")

        // Skipping: the screen follows at once; Spotify's servers catch up later.
        let before = player.requests.filter { $0 == "me/player" }.count
        for n in 131...140 { songs.observe(snapshot(track(n))) }
        precondition(songs.next == track(141) && songs.previous == track(139) && songs.playlistPlaying == FakePlayer.long)
        player.playing = track(140); player.queue = [track(141)]; player.stale = 1
        try await wait("confirmed after a stale reply") { songs.playback?.song == track(140) && songs.playback?.upNext == [track(141)] }
        precondition(player.requests.filter { $0 == "me/player" }.count == before + 2, "Quick skips ask only about the last song")

        // Collapsing is respected until another playlist plays.
        songs.toggle(FakePlayer.long)
        player.playing = track(141); player.queue = []
        songs.observe(snapshot(track(141)))
        try await wait("next song confirmed") { songs.playback?.song == track(141) }
        precondition(songs.open == nil, "A playlist the user closed stays closed")
        let second = FakePlayer.song(FakePlayer.short, 2)
        player.context = FakePlayer.short; player.playing = second
        songs.observe(snapshot(second))
        try await wait("new playlist opens") { songs.open == FakePlayer.short && songs.lists[FakePlayer.short]?.loading == false }
        precondition(songs.next == nil && songs.previous == FakePlayer.song(FakePlayer.short, 1), "The last song has nothing after it")
        print("PASS: skipping is instant, stale replies are retried and closing is respected")

        // Shuffle: the order on screen says nothing about what plays next.
        let first = FakePlayer.song(FakePlayer.short, 0)
        player.playing = first; player.queue = [second]
        songs.observe(snapshot(first, shuffle: true))
        precondition(songs.next == nil && songs.previous?.uri == second.uri)
        try await wait("shuffled queue") { songs.next == second }
        songs.observe(snapshot(second, shuffle: true))
        precondition(songs.previous?.uri == track(141).uri, "Going back must not add to the history")
        print("PASS: shuffle uses Spotify's queue and the songs actually played")

        // Spotify's own playlists aren't listed, but the queue still is.
        player.context = FakePlayer.editorial; player.playing = track(7); player.queue = [track(8)]
        songs.observe(snapshot(track(7)))
        try await wait("unavailable list") { songs.lists[FakePlayer.editorial]?.note.isEmpty == false && songs.playback?.upNext == [track(8)] }
        precondition(songs.open == FakePlayer.editorial && songs.next == track(8) && !songs.lists[FakePlayer.editorial]!.hasMore)
        // A playlist outside the user's own list is named.
        let friend = FakePlayer.song(FakePlayer.unlisted, 0)
        player.context = FakePlayer.unlisted; player.playing = friend
        songs.observe(snapshot(friend))
        try await wait("name") { songs.extraNames[FakePlayer.unlisted] == "Friend's mix" }
        // An album or radio has no playlist at all.
        player.context = nil; player.playing = track(9)
        songs.observe(snapshot(track(9)))
        try await wait("no playlist") { songs.playback?.song == track(9) }
        precondition(songs.playlistPlaying == nil)
        // Playing where Spotify's servers don't report it: show nothing wrong.
        player.stale = 99
        songs.observe(snapshot(track(10)))
        try await wait("gives up") { songs.playback == nil }
        player.stale = 0
        print("PASS: unlisted, editorial and non-playlist playback degrade clearly")

        // A sign-in from before this feature keeps working without the extra.
        player.allowed = false
        songs = browser()
        songs.observe(snapshot(track(3)))
        songs.resume()
        try await wait("permission") { songs.needsPermission }
        let asked = player.requests.filter { $0.hasPrefix("me/player") }.count
        for n in 4..<50 { songs.observe(snapshot(track(n))) }
        songs.toggle(FakePlayer.long)
        try await wait("songs without permission") { songs.lists[FakePlayer.long]?.loading == false }
        precondition(songs.position(in: songs.lists[FakePlayer.long]!.songs) == 49 && player.requests.filter { $0.hasPrefix("me/player") }.count == asked, "Ask once, not on every song")
        songs.reset()
        precondition(songs.lists.isEmpty && songs.open == nil && !songs.needsPermission, "Another account starts clean")
        precondition(!SpotifySong(uri: "spotify:local:a:b:c:1", title: "x", artist: "").isPlayable)
        print("PASS: missing permission, account changes and local files are handled")

        // Starting a song: through Spotify's service, on this Mac, or not at all.
        player.allowed = true
        songs = browser()
        var fallbacks = 0
        func start(_ song: String?, _ list: String = FakePlayer.long) async throws -> Int {
            let plays = player.plays.count, before = fallbacks
            songs.play(song, in: list) { fallbacks += 1 }
            try await wait("play finishes") { player.plays.count > plays || fallbacks > before }
            try await Task.sleep(nanoseconds: 20_000_000)
            return fallbacks - before
        }
        let chosen = track(5).uri
        var used = try await start(chosen)
        precondition(used == 0 && player.plays.count == 1 && player.plays[0].path == "me/player/play?device_id=mac1")
        precondition(player.plays[0].body.contains(#""context_uri":"spotify:playlist:\#(FakePlayer.long)""#) && player.plays[0].body.contains(#""offset":{"uri":"\#(chosen)"}"#))
        used = try await start(nil)
        precondition(used == 0 && !player.plays[1].body.contains("offset") && player.requests.filter { $0 == "me/player/devices" }.count == 1, "Look this Mac up once")
        // Spotify restarted with a new ID: found again without the fallback.
        player.devices = #"{"id":"mac2","name":"my mac","type":"computer"}"#
        player.playReplies = [(404, "Device not found")]
        used = try await start(chosen)
        precondition(used == 0 && player.plays.last!.path.hasSuffix("mac2"))
        // Refused or offline: the old way still plays it, once.
        player.playReplies = [(403, "Restriction violated")]
        used = try await start(chosen)
        precondition(used == 1 && !songs.needsControl)
        player.offline = true
        used = try await start(chosen)
        precondition(used == 1)
        player.offline = false
        // Never on another device, even if that is all Spotify offers.
        let mine = #"{"id":"mac3","name":"Renamed","type":"Computer"}"#
        for (devices, open, allowed) in [(#"{"id":"phone","name":"My Mac","type":"Smartphone"}"#, true, false), (#"{"id":"web","name":"Web Player (Chrome)","type":"Computer"}"#, true, false),
                                         (mine + #",{"id":"other","name":"Office","type":"Computer"}"#, true, false), (mine, false, false), (mine, true, true),
                                         (#"{"id":"bad id&x=1","name":"My Mac","type":"Computer"}"#, true, false), ("", true, false)] {
            songs = browser()
            player.devices = devices
            spotifyIsOpen = open
            let count = player.plays.count
            used = try await start(chosen)
            precondition(used == (allowed ? 0 : 1) && player.plays.count == count + (allowed ? 1 : 0), "Wrong device choice: \(devices)")
        }
        // A sign-in without this permission asks for it once and still plays.
        player.playReplies = [(403, #"{"error":{"status":403,"message":"Insufficient client scope"}}"#)]
        player.devices = mine
        songs = browser()
        used = try await start(chosen)
        precondition(used == 1 && songs.needsControl)
        let count = player.plays.count
        used = try await start(chosen)
        precondition(used == 1 && player.plays.count == count, "Don't ask Spotify again until allowed")
        // Clicking quickly plays only the last choice; bad IDs play nothing.
        songs = browser()
        let quick = player.plays.count, expected = fallbacks
        for n in 0..<20 { songs.play(track(n).uri, in: FakePlayer.long) { fallbacks += 1 } }
        songs.play("spotify:track:bad", in: FakePlayer.long) { fallbacks += 1 }
        try await Task.sleep(nanoseconds: 50_000_000)
        precondition(player.plays.count == quick + 1 && player.plays.last!.body.contains(track(19).uri) && fallbacks == expected)
        print("PASS: songs start on this Mac without Spotify's window, with a safe fallback")
    }
}
