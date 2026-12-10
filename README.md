# AzuraCast Now Playing — Lyrion Music Server plugin

Shows **album artwork, artist, title and album** for AzuraCast radio streams in LMS (9.x),
using AzuraCast's now-playing API (`/api/nowplaying/<station>`). It also adds an
**AzuraCast Now Playing** entry under *Radio* for browsing and favoriting the stations on your servers.

*Unofficial community plugin; not affiliated with or endorsed by the AzuraCast project.*

## How it works

| Stream URL you play / favorite                         | API used                         |
|--------------------------------------------------------|----------------------------------|
| `https://host/listen/<shortcode>/radio.mp3`            | `https://host/api/nowplaying/<shortcode>` |
| `https://host/public/<shortcode>/playlist.pls` / `.m3u`| same                             |
| `https://host/radio/8000/radio.mp3`, `http://host:8000/radio.mp3` | `https://host/api/nowplaying` (matched against each station's mount URLs) |

* **Metadata provider:** LMS asks the plugin for the current track's metadata. The plugin
  answers from a cache and refreshes it in the background, so LMS never waits on the API.
  When the song ends (based on the API's `remaining` value), it polls again while a player is on the station.
* **ICY sync:** when the stream's in-band title changes, the plugin fetches the API right
  away. If the API hasn't caught up yet, it retries up to 4 times, 4 seconds apart. It also
  checks `playing_next`. The new artwork is applied after the player's buffer delay, the same
  delay LMS uses for titles, so the picture changes when the song you hear changes.
* If a URL turns out not to be AzuraCast, it's ignored for 10 minutes and LMS's normal
  ICY metadata is used.

## Install (Debian / aarch64, manual)

```sh
sudo mkdir -p /usr/share/squeezeboxserver/Plugins
sudo cp -r AzuraCastNowPlaying /usr/share/squeezeboxserver/Plugins/
sudo chown -R squeezeboxserver:nogroup /usr/share/squeezeboxserver/Plugins/AzuraCastNowPlaying
sudo systemctl restart lyrionmusicserver   # or: logitechmediaserver
```

Then open *Settings → Plugins*, make sure **AzuraCast Now Playing** is enabled, and optionally add your
server (e.g. `https://stream.stablescripts.com`) in its settings to get the browse menu.

Existing favorites such as `https://stream.stablescripts.com/listen/lithium/radio.mp3`
work as-is. You don't need to change them.

## Troubleshooting

*Settings → Advanced → Logging* → set **plugin.azuracastnowplaying** to *Debug*, then look in
`/var/log/squeezeboxserver/server.log` for lines mentioning AzuraCast.

## Packaging and the plugin repository

`./package.sh` builds `AzuraCastNowPlaying-<version>.zip` and regenerates `repo/repo.xml` with the
matching version, URL and SHA1. Upload both files to `BASE_URL`, which defaults to
`https://www.stablescripts.com/lyrion-plugins`. To publish somewhere else, run
`BASE_URL=https://host/path ./package.sh`.

To release a new version: bump `<version>` in `AzuraCastNowPlaying/install.xml`, run `./package.sh`,
and upload the new zip and `repo.xml`. Then add
`https://www.stablescripts.com/lyrion-plugins/repo.xml` under *Settings → Plugins →
Additional Repositories* in Lyrion.
