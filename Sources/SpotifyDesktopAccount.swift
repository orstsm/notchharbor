import Foundation

/// Recognizes which account Spotify Desktop is using, so the matching playlists
/// can be shown without asking. Spotify keeps one "<user ID>-user" folder per
/// account and touches the active one. Only folder names and dates are read:
/// never the files inside, and never Spotify's own preferences or credentials.
enum SpotifyDesktopAccount {
    static let folder = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Spotify/Users", isDirectory: true)
    private static let suffix = "-user"

    static func current(in folder: URL = folder) -> String? {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else { return nil }
        var newest: (id: String, date: Date)?
        for entry in entries.prefix(256) {
            let name = entry.lastPathComponent
            guard name.hasSuffix(suffix), let values = try? entry.resourceValues(forKeys: keys),
                  values.isDirectory == true, values.isSymbolicLink != true,
                  let date = values.contentModificationDate,
                  let id = String(name.dropLast(suffix.count)).removingPercentEncoding,
                  SpotifyAccount.isValidID(id) else { continue }
            if date > (newest?.date ?? .distantPast) { newest = (id, date) }
        }
        return newest?.id
    }
}
