import SwiftUI

struct SpotifyCover: View {
    @ObservedObject var controller: SpotifyController
    let size: CGFloat
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: max(4, size * 0.12)).fill(.white.opacity(0.12))
            Image(systemName: "music.note").font(.system(size: size * 0.35)).foregroundStyle(.secondary)
            if let image = controller.artwork {
                Image(nsImage: image).resizable().scaledToFill()
            }
        }.frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: max(4, size * 0.12)))
    }
}

/// A playback indicator, not microphone/audio-level analysis.
struct CollapsedSpotifyView: View {
    @ObservedObject var controller: SpotifyController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let physicalWidth: CGFloat
    var body: some View {
        HStack(spacing: 0) {
            SpotifyCover(controller: controller, size: 22).frame(width: 44)
            Color.clear.frame(width: physicalWidth)
            TimelineView(.animation(minimumInterval: 0.2, paused: reduceMotion || controller.snapshot?.playing != true)) { context in
                HStack(alignment: .center, spacing: 2) {
                    ForEach(0..<4) { index in
                        Capsule().fill(.pink)
                            .frame(width: 3, height: reduceMotion ? CGFloat(8 + index * 2) :
                                CGFloat(6 + 10 * abs(sin(context.date.timeIntervalSinceReferenceDate * 3 + Double(index) * 1.7))))
                    }
                }.frame(width: 44, height: 22)
            }
        }.frame(maxHeight: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Spotify playing on this Mac: \(controller.snapshot?.title ?? "Music"). Hover or click to open music controls.")
    }
}

struct SpotifyView: View {
    @ObservedObject var controller: SpotifyController
    @ObservedObject var library: SpotifyLibrary
    @State private var seeking = false
    @State private var seekPosition = 0.0
    @State private var changingVolume = false
    @State private var soundVolume = 50.0
    @State private var showingVolume = false

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
          VStack(alignment: .leading, spacing: 6) {
            if let track = controller.snapshot {
                    VStack(alignment: .leading, spacing: 12) {
                      HStack(spacing: 12) {
                        SpotifyCover(controller: controller, size: 66)
                        VStack(alignment: .leading, spacing: 3) {
                          HStack(alignment: .center, spacing: 8) {
                            Text(track.title.isEmpty ? "Choose a song in Spotify" : track.title)
                                .font(.headline).lineLimit(2).help(track.title).frame(maxWidth: .infinity, alignment: .leading)
                            SpotifyLaunchButton(controller: controller)
                          }
                            Text(track.artist).font(.callout).foregroundStyle(.pink).lineLimit(1)
                            Text(controller.playbackDescription).font(.caption2).foregroundStyle(.secondary)
                        }
                      }
                        TimelineView(.animation(minimumInterval: 1, paused: !track.playing)) { context in
                            VStack(spacing: 3) {
                                Slider(value: Binding(get: { seeking ? seekPosition : track.elapsed(since: controller.sampledAt, now: context.date) },
                                                      set: { seekPosition = $0 }), in: 0...max(1, track.duration), onEditingChanged: { editing in
                                    seeking = editing
                                    if !editing { controller.send(.seek(seekPosition)) }
                                }).tint(.white).controlSize(.mini)
                                    .disabled(track.duration <= 0)
                                    .accessibilityLabel("Spotify playback position")
                                HStack {
                                    Text(Self.time(track.elapsed(since: controller.sampledAt, now: context.date)))
                                    Spacer()
                                    Text(Self.time(track.duration))
                                }.font(.caption2.monospacedDigit()).foregroundStyle(.pink)
                            }
                        }
                        HStack(spacing: 18) {
                            Button { showingVolume.toggle() } label: {
                                Image(systemName: "speaker.wave.2.fill")
                            }.help("Spotify volume").accessibilityLabel("Show Spotify volume")
                            Button { controller.send(.previous) } label: {
                                Image(systemName: "backward.fill")
                            }.accessibilityLabel("Previous track")
                            Button { controller.togglePlayback() } label: {
                                Image(systemName: track.playing ? "pause.fill" : "play.fill").font(.title2)
                                    .frame(width: 30, height: 30).contentShape(Rectangle())
                            }.accessibilityLabel(track.playing ? "Pause Spotify" : "Play Spotify")
                            Button { controller.send(.next) } label: {
                                Image(systemName: "forward.fill")
                            }.accessibilityLabel("Next track")
                            Spacer(minLength: 0)
                            Menu {
                                Button(track.shuffle ? "Turn Shuffle Off" : "Turn Shuffle On") { controller.send(.shuffle) }
                                    .disabled(!track.canShuffle)
                                Button(track.repeating ? "Turn Repeat Off" : "Turn Repeat On") { controller.send(.repeatTrack) }
                                    .disabled(!track.canRepeat)
                                Divider()
                                Button("Refresh") { controller.refresh() }.disabled(controller.busy)
                                Button("Open Spotify") { controller.openSpotify() }
                            } label: { Image(systemName: "ellipsis") }
                                .menuStyle(.borderlessButton).fixedSize().help("More Spotify controls")
                        }.buttonStyle(.plain).foregroundStyle(.white)
                        if showingVolume {
                            Slider(value: Binding(get: { changingVolume ? soundVolume : track.volume },
                                                  set: { soundVolume = $0 }), in: 0...100, onEditingChanged: { editing in
                                changingVolume = editing
                                if !editing { controller.send(.volume(soundVolume)) }
                            }).controlSize(.mini).tint(.white)
                                .accessibilityLabel("Spotify volume")
                        }
                        SpotifyUpNextView(library: library, songs: library.songs)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                if !controller.message.isEmpty {
                    HStack {
                        Text(controller.message).font(.caption2).foregroundStyle(.secondary).lineLimit(3)
                        Button("Retry") { controller.connect() }.font(.caption)
                    }
                }
            } else {
                VStack(spacing: 12) {
                    Label("Spotify", systemImage: "music.note").font(.headline)
                    Text(controller.message).font(.callout).multilineTextAlignment(.center)
                    HStack {
                        Button("Open Spotify") { controller.openSpotify() }
                            .buttonStyle(.borderedProminent).tint(.green)
                        Button(controller.busy ? "Connecting…" : "Try Again") { controller.connect() }.disabled(controller.busy)
                    }
                }.frame(maxWidth: .infinity).padding(.vertical, 12)
            }
          }.frame(maxWidth: .infinity, alignment: .topLeading)
          Divider()
          SpotifyPlaylistPane(library: library, controller: controller).frame(maxWidth: .infinity, alignment: .topLeading)
        }.padding(.vertical, 6)
        .onAppear { controller.appear() }
        .onDisappear { controller.disappear() }
    }

    private static func time(_ seconds: Double) -> String {
        let value = seconds.isFinite ? Int(min(86400, max(0, seconds))) : 0
        return String(format: "%d:%02d", value / 60, value % 60)
    }
}

private struct SpotifyLaunchButton: View {
    let controller: SpotifyController
    private static let icon: NSImage? = {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.spotify.client") else { return nil }
        return NSWorkspace.shared.icon(forFile: app.path)
    }()
    var body: some View {
        Button { controller.openSpotify() } label: {
            if let icon = Self.icon { Image(nsImage: icon).resizable().scaledToFit().frame(width: 24, height: 24) }
            else { Text("Spotify").font(.caption) }
        }.buttonStyle(.plain).help("Open Spotify").accessibilityLabel("Open Spotify")
    }
}

private struct SpotifyPlaylistPane: View {
    @ObservedObject var library: SpotifyLibrary
    let controller: SpotifyController
    @State private var showSetup = false
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Your playlists").font(.headline)
                    if let account = library.account { Text(account.name).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                    if library.differsFromDesktop { Text("Spotify is using another account").font(.caption2).foregroundStyle(.orange).lineLimit(1) }
                }
                Spacer()
                if library.busy { ProgressView().controlSize(.small) }
                Button { library.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(library.status != .ready || library.busy).help("Refresh playlists").accessibilityLabel("Refresh playlists")
                Button { showSetup.toggle() } label: { Image(systemName: "gearshape") }
                    .help("Spotify account").accessibilityLabel("Spotify account")
            }.buttonStyle(.plain)
            if showSetup {
                SpotifyLibrarySetup(library: library)
            } else if library.status != .ready {
                SpotifyConnectPrompt(library: library)
            } else {
                SpotifySongBrowserView(library: library, songs: library.songs, controller: controller)
                if !library.message.isEmpty { Text(library.message).font(.caption2).foregroundStyle(.secondary) }
            }
        }
        .onAppear { library.appear() }
        .onDisappear { library.disappear() }
        .onChange(of: library.status) { status in if status == .ready { showSetup = false } }
    }
}

/// Which playlist is on, and the songs around the current one.
private struct SpotifyUpNextView: View {
    @ObservedObject var library: SpotifyLibrary
    @ObservedObject var songs: SpotifySongBrowser
    var body: some View {
        let playlist = songs.playlistPlaying.flatMap { id in library.playlists.first { $0.id == id }?.name ?? songs.extraNames[id] }
        if playlist != nil || songs.next != nil || songs.previous != nil {
            VStack(alignment: .leading, spacing: 4) {
                if let playlist { line("Playlist", playlist, tint: .green) }
                if let song = songs.next { line("Next", song.title, detail: song.artist) }
                if let song = songs.previous { line("Previous", song.title, detail: song.artist) }
            }.padding(.top, 2)
        }
    }
    private func line(_ label: String, _ text: String, detail: String = "", tint: Color = .white) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label).foregroundStyle(.secondary).frame(width: 50, alignment: .leading)
            (Text(text).foregroundColor(tint) + Text(detail.isEmpty ? "" : " · \(detail)").foregroundColor(.secondary)).lineLimit(1)
        }.font(.caption).help(detail.isEmpty ? text : "\(text) · \(detail)")
            .accessibilityElement(children: .combine)
    }
}

/// Playlists that open in place to show their songs, one at a time.
struct SpotifySongBrowserView: View {
    @ObservedObject var library: SpotifyLibrary
    @ObservedObject var songs: SpotifySongBrowser
    let controller: SpotifyController

    private enum Row: Identifiable {
        case song(SpotifySong, playlist: String, index: Int, label: String)
        case text(String, playlist: String)
        case loading(String)
        case more(String)
        var id: String {
            switch self {
            case .song(_, let id, let index, _): return "song:\(id):\(index)"
            case .text(_, let id): return "text:\(id)"
            case .loading(let id): return "loading:\(id)"
            case .more(let id): return "more:\(id)"
            }
        }
    }

    private struct PlaylistEntry: Identifiable {
        let id: String
        let name: String
    }

    private var entries: [PlaylistEntry] {
        var entries = library.playlists.map { PlaylistEntry(id: $0.id, name: $0.name) }
        if let id = songs.playlistPlaying, let name = songs.extraNames[id], !entries.contains(where: { $0.id == id }) { entries.insert(PlaylistEntry(id: id, name: name), at: 0) }
        return entries
    }

    private func rows(_ id: String) -> [Row] {
        var result: [Row] = []
        let list = songs.lists[id] ?? SpotifySongList()
        for (index, song) in list.songs.enumerated() { result.append(.song(song, playlist: id, index: index, label: "\(index + 1)")) }
        if !list.note.isEmpty { result.append(.text(list.note, playlist: id)) }
        // Songs Spotify won't list can still be shown from its play queue.
        if list.songs.isEmpty, !list.loading, !list.hasMore, songs.playlistPlaying == id, let playback = songs.playback {
            for (index, song) in ([playback.song] + playback.upNext).enumerated() { result.append(.song(song, playlist: id, index: index, label: index == 0 ? "" : "+\(index)")) }
        }
        if list.loading { result.append(.loading(id)) } else if list.hasMore && !list.songs.isEmpty { result.append(.more(id)) }
        return result
    }

    private var currentRow: String? {
        guard let id = songs.open, let list = songs.lists[id], songs.playlistPlaying == nil || songs.playlistPlaying == id else { return nil }
        if list.songs.isEmpty { return songs.playlistPlaying == id ? "song:\(id):0" : nil }
        return songs.position(in: list.songs).map { "song:\(id):\($0)" }
    }

    var body: some View {
        let current = currentRow
        VStack(alignment: .leading, spacing: 6) {
            if songs.needsPermission || songs.needsControl {
                HStack {
                    Text(songs.needsPermission ? "Allow access to see what’s playing and what’s next." : "Allow access to play songs without opening Spotify.").font(.caption2).foregroundStyle(.secondary)
                    Button(library.authorizing ? "Waiting…" : "Allow…") { library.connect() }.font(.caption2).disabled(library.busy)
                }
            }
            // Two plain lists rather than one with pinned rows: SwiftUI can draw
            // nothing after a long section inside a lazy list is removed.
            VStack(alignment: .leading, spacing: 4) {
                if let open = entries.first(where: { $0.id == songs.open }) {
                    playlistRow(open.id, open.name)
                    songList(open.id, current: current).id(open.id)
                } else {
                    playlistList
                }
            }.frame(height: 230, alignment: .top)
        }
    }

    private var playlistList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(entries) { playlistRow($0.id, $0.name) }
                    if library.hasMore {
                        Button("Load more playlists") { library.loadMore() }.disabled(library.busy)
                            .onAppear { library.loadMore() }
                    }
                }
            }.onAppear { if let id = songs.lastOpened { proxy.scrollTo(id, anchor: .center) } }
        }
    }

    private func songList(_ id: String, current: String?) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(rows(id)) { row in view(for: row, current: current) }
                }
            }
            .onAppear { if let current { proxy.scrollTo(current, anchor: .center) } }
            .onChange(of: current) { row in if let row { withAnimation { proxy.scrollTo(row, anchor: .center) } } }
        }
    }

    @ViewBuilder private func view(for row: Row, current: String?) -> some View {
        switch row {
        case .song(let song, let id, _, let label): songRow(song, playlist: id, label: label, isCurrent: row.id == current)
        case .text(let text, _): Text(text).font(.caption2).foregroundStyle(.secondary).padding(.leading, 26).padding(.vertical, 2)
        case .loading: ProgressView().controlSize(.small).padding(.leading, 26)
        case .more(let id): Button("More songs") { songs.loadMore(id) }.font(.caption).buttonStyle(.plain).foregroundStyle(.secondary)
                .padding(.leading, 26).onAppear { songs.loadMore(id) }
        }
    }

    private func playlistRow(_ id: String, _ name: String) -> some View {
        let isOpen = songs.open == id, isPlaying = songs.playlistPlaying == id
        return HStack(spacing: 8) {
            Button { songs.toggle(id) } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right").font(.caption2.bold()).foregroundStyle(.secondary).rotationEffect(.degrees(isOpen ? 90 : 0)).frame(width: 10)
                    Image(systemName: isPlaying ? "speaker.wave.2.fill" : "music.note.list").font(.caption).foregroundStyle(.green).frame(width: 16)
                    Text(name).fontWeight(isPlaying ? .semibold : .regular).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                }.contentShape(Rectangle())
            }.help(isOpen ? "Hide songs" : "Show songs").accessibilityLabel("\(name)\(isPlaying ? ", playing" : "")").accessibilityValue(isOpen ? "Open" : "Closed")
            if !isPlaying {
                Button { songs.play(in: id) { controller.playPlaylist(id) } } label: { Image(systemName: "play.fill").font(.caption2).frame(width: 20, height: 20).contentShape(Rectangle()) }
                    .help("Play \(name) in Spotify").accessibilityLabel("Play \(name)")
            }
        }.buttonStyle(.plain).padding(8)
            .background(isPlaying ? Color.green.opacity(0.16) : .white.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
    }

    private func songRow(_ song: SpotifySong, playlist: String, label: String, isCurrent: Bool) -> some View {
        Button { songs.play(song.uri, in: playlist) { controller.playSong(song.uri, in: playlist) } } label: {
            HStack(spacing: 8) {
                Group {
                    if isCurrent { Image(systemName: "speaker.wave.2.fill").foregroundStyle(.green) } else { Text(label).foregroundStyle(.secondary) }
                }.font(.caption2.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.7).frame(width: 26, alignment: .trailing)
                VStack(alignment: .leading, spacing: 1) {
                    Text(song.title).font(.caption).fontWeight(isCurrent ? .semibold : .regular).foregroundStyle(isCurrent ? .green : .white).lineLimit(1)
                    if !song.artist.isEmpty { Text(song.artist).font(.caption2).foregroundStyle(.secondary).lineLimit(1) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.trailing, 6).frame(height: 35) // Equal rows keep long lists exact.
                .background(isCurrent ? Color.white.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 5)).contentShape(Rectangle())
        }.buttonStyle(.plain).disabled(!song.isPlayable).opacity(song.isPlayable ? 1 : 0.5)
            .help(song.isPlayable ? "Play \(song.title)" : "Local file; play it from Spotify").accessibilityLabel("\(song.title), \(song.artist)\(isCurrent ? ", current song" : "")")
    }
}

/// The one thing to do next, if anything, before playlists can be shown.
struct SpotifyConnectPrompt: View {
    @ObservedObject var library: SpotifyLibrary
    private static let dashboard = URL(string: "https://developer.spotify.com/dashboard")!
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if library.hasNewClientID && library.status != .needsClientID {
                Text("You entered a new Client ID. Connect to start using it.").font(.caption)
                connectButton("Connect with New Client ID")
            } else {
                steps
            }
            if !library.message.isEmpty && !(library.hasNewClientID && library.status == .refused) {
                Text(library.message).font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    @ViewBuilder private var steps: some View {
        switch library.status {
        case .needsClientID:
            Text("One-time setup: create a free app in Spotify’s developer dashboard and paste its Client ID here.").font(.caption)
            SpotifyDeveloperFields(library: library)
            connectButton("Connect Playlists")
        case .needsSignIn:
            Text("Connect this Spotify account once. Its playlists then appear whenever Spotify is using it.").font(.caption)
            connectButton("Connect Playlists")
        case .needsUnlock:
            connectButton("Sign In Again")
            Button("Unlock with Mac Password…") { library.unlock() }.font(.caption).disabled(library.busy)
        case .refused:
            HStack {
                Button("Try Again") { library.retry() }.buttonStyle(.borderedProminent).tint(.green)
                Link("Open Dashboard ↗", destination: Self.dashboard)
            }.font(.caption).disabled(library.busy)
            connectButton("Use Another Account", prominent: false)
            Text("Client ID in use: \(library.clientSummary)").font(.caption2.monospaced()).textSelection(.enabled)
        case .ready:
            EmptyView()
        }
    }
    @ViewBuilder private func connectButton(_ title: String, prominent: Bool = true) -> some View {
        if library.authorizing {
            HStack {
                Text("Waiting for your browser…")
                Button("Cancel") { library.cancel() }
            }.font(.caption)
        } else if prominent {
            Button(title) { library.connect() }.buttonStyle(.borderedProminent).tint(.green).font(.caption).disabled(library.busy)
        } else {
            Button(title) { library.connect() }.font(.caption).disabled(library.busy)
        }
    }
}

private struct SpotifyDeveloperFields: View {
    @ObservedObject var library: SpotifyLibrary
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            TextField("Client ID", text: $library.clientID).textFieldStyle(.roundedBorder).font(.caption).disabled(library.busy)
            Text("Redirect address to add in the dashboard:").font(.caption2).foregroundStyle(.secondary)
            Text(SpotifyLibrarySecurity.redirect).font(.caption2.monospaced()).textSelection(.enabled)
            Text("Add each extra Spotify account’s email under User Management. The app owner needs Premium. Never enter a client secret.")
                .font(.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Link("Open developer dashboard ↗", destination: URL(string: "https://developer.spotify.com/dashboard")!).font(.caption2)
        }
    }
}

struct SpotifyLibrarySetup: View {
    @ObservedObject var library: SpotifyLibrary
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let account = library.account {
                Text("Connected account: \(account.name)").font(.caption)
            }
            if library.status != .ready || library.authorizing || library.hasNewClientID {
                SpotifyConnectPrompt(library: library)
            }
            HStack {
                if library.status == .ready && !library.authorizing && !library.hasNewClientID { Button("Connect Another Account…") { library.connect() } }
                if library.account != nil { Button("Disconnect") { library.disconnect() } }
            }.font(.caption).disabled(library.busy)
            Toggle("Stay signed in on this Mac", isOn: $library.remember).font(.caption)
            Text("Saves Spotify access in your Keychain. Applies the next time you connect.").font(.caption2).foregroundStyle(.secondary)
            if library.status != .needsClientID {
                DisclosureGroup("Developer app") { SpotifyDeveloperFields(library: library).padding(.top, 4) }.font(.caption)
            }
            if library.status == .ready && !library.message.isEmpty { Text(library.message).font(.caption2).foregroundStyle(.secondary) }
        }
    }
}

struct MirrorView: View {
    @ObservedObject var controller: MirrorController
    var body: some View {
        VStack(spacing: 12) {
            Text("Quick mirror").font(.headline)
            ZStack {
                Circle().fill(.white.opacity(0.08))
                if controller.running {
                    MirrorPreview(session: controller.session).clipShape(Circle())
                } else {
                    Image(systemName: "camera.fill").font(.system(size: 36)).foregroundStyle(.secondary)
                }
            }.frame(width: 180, height: 180)
                .overlay(Circle().stroke(.white.opacity(0.15), lineWidth: 1))
            Text(controller.message).font(.caption).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            Button(controller.running ? "Stop Camera" : (controller.starting ? "Starting…" : "Start Mirror")) {
                if controller.running { controller.stop() } else { controller.start() }
            }.buttonStyle(.bordered).disabled(controller.starting)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onDisappear { controller.stop() }
    }
}
