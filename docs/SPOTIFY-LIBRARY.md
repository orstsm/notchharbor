# Spotify playback and playlists

**Playback** needs no sign-in. NotchHarbor talks to the Spotify app on your Mac, so the current song and controls appear as soon as Spotify is running. macOS asks once for permission to control Spotify, the first time you open Music.

**Playlists** follow the account the Spotify app is using. Spotify does not hand playlists to other apps on the Mac, so each account is approved once in the browser. After that NotchHarbor recognizes the account and shows its playlists by itself, including after restarts and when you switch accounts in Spotify.

## One-time setup

1. In [Spotify's developer dashboard](https://developer.spotify.com/dashboard), create an app. The app owner needs Spotify Premium. No Apple Developer account is required.
2. Enable Web API and register this exact redirect address: `http://127.0.0.1:43829/callback`.
3. Under **User Management**, add the email of every other Spotify account you will use. Spotify allows the owner plus five others, and refuses everyone else even after a successful sign-in.
4. Copy the **Client ID**, never the Client Secret. In NotchHarbor open Music, paste it, and choose **Connect Playlists**. Approve the account shown in the browser; use **Not you?** there if it is the wrong one.

Repeat only the last click for each further account, while Spotify is using it.

## What to expect

- **Switching accounts:** sign in to another account in Spotify and open Music. A connected account's playlists appear by themselves. A new one shows **Connect Playlists** once. Another account's playlists are never shown in its place.
- **After updating NotchHarbor:** macOS ties the saved sign-in to the exact build, unless the app has an Apple developer certificate. Choose **Sign In Again** (no Mac password) or **Unlock with Mac Password…** once.
- **Every six months:** Spotify ends each approval after 180 days and the browser step is needed again.
- **Stay signed in on this Mac:** on by default. Turn it off before connecting to keep access only until you quit.

Click a playlist to open or close its songs, and its play button to play it from the start. The playlist that is on is marked green and opens by itself at the current song; if you close it, it stays closed until another playlist plays. Click any song to play it; the rest of the playlist follows. The playlist, next and previous song are also shown under the playback controls. With shuffle on, Next comes from Spotify's own queue and Previous from the songs NotchHarbor saw playing.

Spotify does not share the songs of playlists it makes itself (such as Discover Weekly) with other apps. For those, the current song and the queue are shown instead. Local files are listed but must be played from Spotify.

Larger libraries and playlists load further pages as you scroll. The list refreshes when Music is reopened after five minutes, or with the refresh button. There is no background polling: what is playing is checked when Music opens and when the song changes while it is open.

## Privacy and troubleshooting

- To recognize the account, NotchHarbor reads the names and dates of the folders in `~/Library/Application Support/Spotify/Users`. It does not open the files inside, or Spotify's preferences, passwords or credentials.
- NotchHarbor asks Spotify for permission to read private and collaborative playlists, to see what is playing, and to start playback. It cannot change playlists or your account. Accounts connected before a permission was added show **Allow…** once.
- Songs and playlists you choose are started through Spotify's service on this Mac only, because Spotify's local command also opens its window. If that is not possible (offline, or the permission is missing), the local command is used and Spotify may come to the front.
- Sign-in uses PKCE and needs no secret. Renewal access is stored in Keychain; the account's name and ID are stored in NotchHarbor's preferences. No Spotify password is seen or stored.
- **Spotify refuses the account** (error 403): NotchHarbor shows the reason Spotify gave and the Client ID in use. Compare that ID with the one in your dashboard first. Then, in that same app, add the account's exact email under User Management, or restore the owner's Premium, and choose **Try Again**.
- **Changing the Client ID:** paste the new one under the gear → **Developer app**, then choose **Connect with New Client ID**. It takes effect once that sign-in succeeds.
- **Disconnect** removes saved access from this Mac. To revoke it at Spotify, use your account's [Apps page](https://www.spotify.com/account/apps/).
- No browser sign-in starts by itself, and one in progress is canceled when the Mac or display sleeps.

## Acceptance before release

The automated tests use an offline stand-in for Spotify and do not prove live account integration. Verify successful, denied and canceled sign-in, switching between two accounts in Spotify, a restart after more than one hour, an account outside User Management, multiple playlist pages, selecting a playlist, offline fallback and disconnect. Until that is done, do not claim automatic library sync is live-tested or publish it as a verified public integration.

References: [PKCE flow](https://developer.spotify.com/documentation/web-api/tutorials/code-pkce-flow), [redirect rules](https://developer.spotify.com/documentation/web-api/concepts/redirect_uri), [current-user playlists](https://developer.spotify.com/documentation/web-api/reference/get-a-list-of-current-users-playlists), [refresh tokens](https://developer.spotify.com/personal/documentation/web-api/concepts/refresh-tokens), [User Management](https://developer.spotify.com/personal/documentation/web-api/concepts/user-management).
