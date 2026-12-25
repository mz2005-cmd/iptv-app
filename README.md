# IPTV App

A Netflix-style IPTV player for Android and Amazon Fire TV / Firestick, built
with Flutter. Streams public, legal live TV playlists from
[iptv-org](https://github.com/iptv-org/iptv).

## Features

- Category home screen: Kids, Movies, Sports, News, Music, Entertainment
- Favorites: heart button in the player, or long-press any channel card
- Search across all channels by name, group, or language
- Custom launcher icon (red play button) and Fire TV banner
- D-pad remote navigation with focus highlights (Firestick friendly)
- Channel logos, fullscreen Chewie video player
- Remote controls: **OK** = play/pause, **◄ ►** = seek ±10s, **Back** = exit

## How it works

Everything is built in the cloud — no local tools needed:

1. Push this code to a GitHub repo.
2. `.github/workflows/build_apk.yml` compiles a release APK and attaches it
   to a GitHub Release on every push to `main`.
3. `index.html` is served by GitHub Pages as a simple download page with a
   big "Download APK" button.

On the Firestick: open the **Downloader** app, type your GitHub Pages URL,
download the APK, and install it.
