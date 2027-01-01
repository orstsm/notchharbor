import Combine
import Foundation
import SystemConfiguration

struct SpotifySong: Equatable {
    var uri: String
    var title: String
    var artist: String
    /// Local files have no Spotify ID, so Spotify cannot be asked to play them.
    var isPlayable: Bool { SpotifySongURI.isValid(uri) }
    /// Spotify can swap in another release of the same song, with its own ID,
    /// and Spotify Desktop names only the first of several artists.
    func matches(_ other: SpotifySong) -> Bool {
        if uri == other.uri { return true }
        guard title.caseInsensitiveCompare(other.title) == .orderedSame else { return false }
        return artist.isEmpty || other.artist.isEmpty || artist.localizedCaseInsensitiveContains(other.artist) || other.artist.localizedCaseInsensitiveContains(artist)
    }
}

/// The songs read so far from one playlist.
struct SpotifySongList {
    var songs: [SpotifySong] = []
    var offset = 0
    var hasMore = true
    var loading = false
    var note = ""
}

/// What Spotify says is playing: the playlist it came from and what follows.
struct SpotifyPlayback {
    var song: SpotifySong
    var playlist: String?
    var upNext: [SpotifySong]
}

/// The songs inside each playlist, and where playback is among them. Nothing is
/// requested unless Music is on screen, and only when the song changes.
@MainActor
final class SpotifySongBrowser: ObservableObject {
    /// At most one playlist is open; its songs take the place of the others.
    @Published private(set) var open: String? { didSet { if let open { lastOpened = open } } }
    /// Where the list of playlists returns to after closing one.
    private(set) var lastOpened: String?
    @Published private(set) var lists: [String: SpotifySongList] = [:]
    @Published private(set) var playback: SpotifyPlayback?
    @Published private(set) var current: SpotifySong?
    /// This sign-in predates the "what's playing" permission.
    @Published private(set) var needsPermission = false
    /// This sign-in predates permission to start songs without Spotify's window.
    @Published private(set) var needsControl = false
    /// Names of playing playlists that are missing from the loaded library.
    @Published private(set) var extraNames: [String: String] = [:]

    private let fetch: (String) async throws -> SpotifyReply
    private let command: (String, Data) async throws -> SpotifyReply
    private let computerName: () -> String?
    private let onlyComputerIsThisMac: () -> Bool
    private var device: String?
    private var starting: Task<Void, Never>?
    private let isListed: (String) -> Bool
    private let settle: UInt64
    private var active = false
    private var shuffle = false
    private var played: [SpotifySong] = []
    private var checkedKey: String?
    private var checkedAt = Date.distantPast
    private var autoOpened: String?
    private var check: Task<Void, Never>?
    private var loads: [String: Task<Void, Never>] = [:]
    private var generation = 0

    /// `settle` is how long Spotify's servers need to learn about a new song.
    init(settle: TimeInterval = 1, isListed: @escaping (String) -> Bool, fetch: @escaping (String) async throws -> SpotifyReply,
         command: @escaping (String, Data) async throws -> SpotifyReply,
         onlyComputerIsThisMac: @escaping () -> Bool,
         computerName: @escaping () -> String? = { SCDynamicStoreCopyComputerName(nil, nil) as String? }) {
        self.onlyComputerIsThisMac = onlyComputerIsThisMac
        self.command = command
        self.computerName = computerName
        self.isListed = isListed
        self.settle = UInt64(settle * 1_000_000_000)
        self.fetch = fetch
    }

    // MARK: Following playback

    /// Called for every playback update. Cheap: only a changed song does work.
    func observe(_ snapshot: SpotifySnapshot?) {
        guard let snapshot, !snapshot.title.isEmpty else { return }
        let song = SpotifySong(uri: snapshot.uri ?? "", title: snapshot.title, artist: snapshot.artist)
        let changed = current != song
        if changed {
            if let current {
                // Going back returns to the song before, rather than adding one.
                if let last = played.last, last.matches(song) { played.removeLast() } else { played.append(current) }
                if played.count > 50 { played.removeFirst() }
            }
            current = song
        }
        let shuffled = shuffle != snapshot.shuffle
        shuffle = snapshot.shuffle
        if changed || shuffled { update() }
    }

    /// Music is on screen and the account's playlists are available.
    func resume() {
        active = true
        update()
    }
    func pause() {
        active = false
        if check != nil { checkedKey = nil } // Interrupted: ask again next time.
        check?.cancel()
        check = nil
    }
    /// Another account, or a new sign-in with different permissions.
    func reset() {
        generation += 1
        check?.cancel()
        check = nil
        loads.values.forEach { $0.cancel() }
        loads = [:]
        lists = [:]
        extraNames = [:]
        playback = nil
        open = nil
        lastOpened = nil
        autoOpened = nil
        checkedKey = nil
        needsPermission = false
        needsControl = false
        device = nil
        starting?.cancel()
        starting = nil
    }

    private func update() {
        guard active, !needsPermission, let current else { return }
        let key = "\(current.uri)|\(current.title)|\(shuffle)"
        guard key != checkedKey || Date().timeIntervalSince(checkedAt) > 60 else { return }
        checkedKey = key
        checkedAt = Date()
        check?.cancel()
        let token = generation
        check = Task { [weak self] in
            // Skipping quickly through songs asks only about the last one.
            for attempt in 1...3 {
                guard let self else { return }
                if self.playback != nil || attempt > 1 { try? await Task.sleep(nanoseconds: self.settle * UInt64(attempt)) }
                guard !Task.isCancelled, self.generation == token else { return }
                let done = await self.readPlayback(generation: token)
                guard !Task.isCancelled, self.generation == token else { return }
                if done { self.check = nil; return }
            }
            // Playing somewhere Spotify's servers don't report: don't guess.
            self?.playback = nil
            self?.check = nil
        }
    }

    private struct Item: Decodable {
        struct Artist: Decodable { let name: String? }
        let uri: String?
        let name: String?
        let artists: [Artist]?
        var song: SpotifySong? {
            guard let uri, let name, !name.isEmpty else { return nil }
            return SpotifySong(uri: String(uri.prefix(512)), title: String(name.prefix(512)),
                               artist: String((artists ?? []).compactMap(\.name).joined(separator: ", ").prefix(512)))
        }
    }

    /// Returns false when Spotify's servers still report the previous song.
    private func readPlayback(generation token: Int) async -> Bool {
        struct Player: Decodable { struct Context: Decodable { let uri: String? }; let context: Context?; let item: Item? }
        struct Queue: Decodable { let queue: [Item?]? }
        do {
            let reply = try await fetch("me/player")
            guard generation == token, !Task.isCancelled else { return true }
            if reply.status == 403 || reply.status == 401 { needsPermission = true; playback = nil; return true }
            guard reply.status == 200, let player = try? JSONDecoder().decode(Player.self, from: reply.body),
                  let song = player.item?.song, let current, song.matches(current) else { return false }
            let playlist = Self.playlistID(player.context?.uri)
            playback = SpotifyPlayback(song: song, playlist: playlist, upNext: [])
            if let playlist, playlist != autoOpened {
                autoOpened = playlist
                open = playlist
            } else if playlist == nil { autoOpened = nil }
            if let playlist {
                if !isListed(playlist) { findName(playlist) }
                if open == playlist { load(playlist) }
            }
            let queued = try await fetch("me/player/queue")
            guard generation == token, !Task.isCancelled else { return true }
            if queued.status == 200, let queue = try? JSONDecoder().decode(Queue.self, from: queued.body) {
                playback?.upNext = Array((queue.queue ?? []).compactMap { $0?.song }.prefix(20))
            }
            return true
        } catch { return true } // Offline or rate limited; the next song tries again.
    }
    static func playlistID(_ uri: String?) -> String? {
        guard let parts = uri?.split(separator: ":"), parts.count >= 3, parts[parts.count - 2] == "playlist" else { return nil }
        let id = String(parts[parts.count - 1])
        return SpotifyPlaylistID.isValid(id) ? id : nil
    }

    /// Names a playing playlist that isn't in the user's own list.
    private func findName(_ id: String) {
        guard extraNames[id] == nil else { return }
        extraNames[id] = "Current playlist"
        let token = generation
        Task { [weak self] in
            struct Reply: Decodable { let name: String }
            guard let self, let reply = try? await self.fetch("playlists/\(id)?fields=name"), reply.status == 200, self.generation == token,
                  let name = try? JSONDecoder().decode(Reply.self, from: reply.body).name, !name.isEmpty else { return }
            self.extraNames[id] = String(name.prefix(512))
        }
    }

    // MARK: Songs

    func toggle(_ id: String) {
        open = open == id ? nil : id
        if open == id { load(id) }
    }
    func loadMore(_ id: String) { load(id, more: true) }

    /// Loads the first songs, continuing until the current one is included.
    /// Bounded: very long playlists continue on scroll.
    private func load(_ id: String, more: Bool = false) {
        guard SpotifyPlaylistID.isValid(id) else { return }
        var list = lists[id] ?? SpotifySongList()
        guard !list.loading, list.hasMore else { return }
        let seeking = playback?.playlist == id
        if !more && !list.songs.isEmpty && !(seeking && position(in: list.songs) == nil) { return }
        list.loading = true
        list.note = ""
        lists[id] = list
        let token = generation
        loads[id] = Task { [weak self] in
            for page in 0..<(seeking ? 10 : 1) {
                guard let self, self.generation == token, !Task.isCancelled else { return }
                if page > 0, self.position(in: self.lists[id]?.songs ?? []) != nil { break }
                guard await self.readPage(id, generation: token) else { break }
            }
            guard let self, self.generation == token else { return }
            self.lists[id]?.loading = false
            self.loads[id] = nil
        }
    }

    /// Returns whether another page can be read.
    private func readPage(_ id: String, generation token: Int) async -> Bool {
        struct Page: Decodable {
            struct Entry: Decodable { let item: Item?; let track: Item? }
            let items: [Entry?]
            let next: String?
        }
        let offset = lists[id]?.offset ?? 0
        let song = "uri,name,artists(name)"
        do {
            let reply = try await fetch("playlists/\(id)/items?limit=100&offset=\(offset)&fields=next,items(item(\(song)),track(\(song)))")
            guard generation == token, !Task.isCancelled else { return false }
            switch reply.status {
            case 200:
                let page = try JSONDecoder().decode(Page.self, from: reply.body)
                lists[id]?.songs += page.items.compactMap { ($0?.item ?? $0?.track)?.song }
                lists[id]?.offset = offset + page.items.count
                let more = page.next != nil && !page.items.isEmpty && offset < 20_000
                lists[id]?.hasMore = more
                if !more, lists[id]?.songs.isEmpty == true { lists[id]?.note = "This playlist is empty." }
                return more
            case 403, 404:
                lists[id]?.hasMore = false
                lists[id]?.note = "Spotify doesn’t share this playlist’s songs with other apps."
            default:
                lists[id]?.note = "Could not load these songs. Close and open the playlist to retry."
            }
        } catch {
            guard generation == token, !Task.isCancelled else { return false }
            lists[id]?.note = "Could not load these songs. Close and open the playlist to retry."
        }
        return false
    }

    // MARK: Starting playback

    /// Starts a playlist, or one song in it, through Spotify's service. Spotify
    /// Desktop's own scripting command always brings its window forward, so it
    /// is only the fallback. Starting the same song twice is harmless.
    func play(_ song: String? = nil, in playlist: String, fallback: @escaping () -> Void) {
        guard SpotifyPlaylistID.isValid(playlist), song.map(SpotifySongURI.isValid) ?? true else { return }
        starting?.cancel()
        let token = generation
        starting = Task { [weak self] in
            let started = await self?.startRemotely(song, in: playlist) ?? false
            guard let self, self.generation == token, !Task.isCancelled else { return }
            self.starting = nil
            if !started { fallback() }
        }
    }

    private func startRemotely(_ song: String?, in playlist: String) async -> Bool {
        struct Body: Encodable { struct Offset: Encodable { let uri: String }; let context_uri: String; let offset: Offset? }
        guard !needsControl, let body = try? JSONEncoder().encode(Body(context_uri: "spotify:playlist:\(playlist)", offset: song.map(Body.Offset.init))) else { return false }
        for _ in 0..<2 {
            let known = device != nil
            if device == nil { device = await findThisMac() }
            guard let device, !Task.isCancelled else { return false }
            guard let reply = try? await command("me/player/play?device_id=\(device)", body) else { return false }
            if (200..<300).contains(reply.status) { return true }
            if reply.status == 403, String(data: reply.body.prefix(1024), encoding: .utf8)?.localizedCaseInsensitiveContains("scope") == true { needsControl = true }
            self.device = nil
            // Spotify gives this Mac a new ID now and then; look it up once more.
            guard reply.status == 404, known else { return false }
        }
        return false
    }

    /// Only ever this Mac: never start music on a phone or speaker elsewhere.
    private func findThisMac() async -> String? {
        struct Reply: Decodable {
            struct Device: Decodable { let id: String?; let name: String?; let type: String?; let is_restricted: Bool? }
            let devices: [Device]
        }
        guard let reply = try? await fetch("me/player/devices"), reply.status == 200,
              let devices = try? JSONDecoder().decode(Reply.self, from: reply.body).devices else { return nil }
        let computers = devices.filter { $0.type?.lowercased() == "computer" && $0.is_restricted != true && !Self.comparable($0.name ?? "").hasPrefix("web player") }
        let name = Self.comparable(computerName() ?? "")
        var matches = computers.filter { !name.isEmpty && Self.comparable($0.name ?? "") == name }
        if matches.isEmpty, onlyComputerIsThisMac() { matches = computers }
        guard matches.count == 1, let id = matches[0].id, !id.isEmpty, id.count <= 128,
              id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }) else { return nil }
        return id
    }
    private static func comparable(_ name: String) -> String {
        name.replacingOccurrences(of: "\u{2019}", with: "'").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    // MARK: Position

    /// Where the current song is. The same song can appear twice; an exact ID
    /// match wins over a same-name one.
    func position(in songs: [SpotifySong]) -> Int? {
        guard let current else { return nil }
        return songs.firstIndex { $0.uri == current.uri } ?? songs.firstIndex { $0.matches(current) }
    }

    /// Kept while a new song is being confirmed, so the screen doesn't flicker.
    var playlistPlaying: String? { playback?.playlist }
    private var playingSongs: [SpotifySong] { playlistPlaying.flatMap { lists[$0]?.songs } ?? [] }

    /// Spotify's own queue is right even with shuffle on; the playlist order is
    /// the fallback until it arrives.
    var next: SpotifySong? {
        if let current, let playback, playback.song.matches(current), let first = playback.upNext.first { return first }
        guard !shuffle, let index = position(in: playingSongs), index + 1 < playingSongs.count else { return nil }
        return playingSongs[index + 1]
    }
    var previous: SpotifySong? {
        if !shuffle, let index = position(in: playingSongs) { return index > 0 ? playingSongs[index - 1] : nil }
        return played.last
    }
}
