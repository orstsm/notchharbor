# NotchHarbor 2.18.0

Spotify playlists now follow the account you use in Spotify, and you can see and choose songs without leaving the notch.

## Spotify

- **Recognizes your account.** NotchHarbor notices which account the Spotify app is using and shows that account's playlists. Each account is approved once in the browser; switching accounts in Spotify switches the playlists.
- **Open a playlist to see its songs.** The current song is marked, and choosing a song plays it. Closing the playlist returns to your full list.
- **See what is on:** the current playlist and the next and previous songs appear under the playback controls.
- **Choosing a song no longer brings Spotify to the front.** If Spotify's service cannot be reached, the local command is used and its window may still open.
- **Clearer help when Spotify refuses a connection:** NotchHarbor shows Spotify's own reason and the Client ID in use, and a changed Client ID takes effect after the next sign-in.
- Copy, paste and select-all now work in text fields, including the Client ID field.

Playlists are optional and need your own Spotify developer Client ID; its owner needs Spotify Premium. See the [setup guide](https://github.com/orstsm/notchharbor/blob/main/docs/SPOTIFY-LIBRARY.md). Spotify does not share the songs of playlists it makes itself, such as Discover Weekly.

## Keyboard sounds and sleep

- New switch: **Settings → Keyboard Sounds → Play keyboard and mouse sounds**. macOS 27.3 and later can show a “keyboard and mouse” notice while an app listens for key presses. Turning sounds off stops the listening; the notch, Spotify and Mirror keep working.
- Keyboard listening starts once after the Mac wakes instead of twice, and permission checks stop while the display is off.

## For people who build it themselves

- `scripts/setup_local_signing.sh` creates an optional signing certificate for your own Mac, so Input Monitoring approval carries over between local builds. Downloads from GitHub do not use it.

## Updating

- **From MechaKeys (2.13.1 or older):** its update check cannot find this version, because the project was renamed. Download it once by hand: quit MechaKeys, move **NotchHarbor.app** to Applications, then move the old **MechaKeys.app** to the Trash so that only one copy stays installed. Your settings and custom sound packs are kept. Later updates can be found from Settings → Updates.
- macOS may ask you to approve the app and Input Monitoring again. If you connected playlists before, choose **Sign In Again** once.

This community build is ad-hoc signed and not notarized by Apple. No battery-life percentage is claimed.
