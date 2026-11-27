# DownDone

A native macOS download manager for files, video, audio, torrents, cloud storage, and direct file sharing.

DownDone brings these workflows into one SwiftUI application, with an English source interface and 17 bundled languages. Its download engines are included in the macOS app, so users do not need Homebrew, Python, or command-line setup.

## Features

- **Files:** download direct HTTP/HTTPS links with multiple connections, pause and resume, a queue, and download history.
- **Video and audio:** inspect media links, choose quality and output format, and download with yt-dlp and FFmpeg.
- **BitTorrent:** open magnet links and `.torrent` files, choose individual files, and manage transfers in the same queue.
- **Cloud storage:** connect Google Drive, Dropbox, OneDrive, and Yandex Disk to browse folders and download files.
- **Public cloud links:** download supported shared links without connecting an account; folder support depends on the provider.
- **Direct sharing:** send files and folders over encrypted WebRTC connections; recipients can receive them in a browser.
- **Download browser:** resolve downloads in an isolated WebKit session.
- **Desktop controls:** light and dark themes, a compact window, keyboard shortcuts, and sleep prevention during transfers.
- **Local sharing:** discover devices on the local network and transfer files directly over an encrypted connection.

## Requirements

- macOS 15 or later on Apple Silicon.
- Xcode with Swift 6 support to build the macOS app.
- Internet access for remote downloads and WebRTC signaling; direct connectivity is required for P2P sharing.

## Cloud connections

Open **Storages → Add Storage** and choose a provider.

| Provider | Connection method |
|---|---|
| Google Drive | Supply your own OAuth Client ID and Client Secret, then authorize in the system browser |
| Dropbox | Authorize in the system browser using rclone's built-in OAuth client |
| OneDrive | Choose a personal or business drive and authorize in the system browser |
| Yandex Disk | Supply an OAuth token |

Account credentials are stored in macOS Keychain. DownDone uses private temporary configs for cloud operations and does not modify the user's rclone configuration. Supported existing rclone remotes can also be used.

Provider requirements differ. Public Google Drive and OneDrive folders require a connected account; public Dropbox folders are downloaded as ZIP archives. Some media links require authentication or cookies, and available formats depend on the source.

## Build for macOS

Third-party helper binaries are not stored in Git. Before building, restore the required files under `Vendor/Binaries/` and `Vendor/WebRTC/` using the provenance, hashes, and source information in `Vendor/bundled-components.json` and the scripts under `scripts/`.

From the repository root:

```sh
xcodebuild \
  -project DownDone.xcodeproj \
  -scheme DownDone \
  -configuration Debug \
  -derivedDataPath build \
  CODE_SIGNING_ALLOWED=YES \
  build

open build/Build/Products/Debug/DownDone.app
```

Development signing uses an Apple Development identity. Building and distributing a Developer ID signed, notarized app requires the corresponding Apple credentials.

## Distribution

```sh
scripts/build-dist.sh
scripts/create-zip.sh
scripts/create-dmg.sh
```

The output is written to `dist/`. The resulting `.app` includes its helper engines and can be distributed as a ZIP or DMG. Local builds may require first-launch approval in **System Settings → Privacy & Security**.

App updates use Sparkle and signed update archives. Component versions and integrity information are available in **Settings → Components**.

## Verification

```sh
python3 scripts/check-l10n.py
scripts/run-verify.sh
```

Verification tools cover cloud credentials, provider routing, queues, downloads, media, torrents, P2P protocols, and localization. Some suites use isolated temporary files and test Keychain entries. Passing automated checks does not establish that every provider, media platform, browser, or network configuration has been tested with a real account or transfer.

## Data and privacy

- Application data lives under `~/Library/Application Support/DownDone`.
- OAuth tokens and client secrets are stored separately in Keychain.
- Temporary credential files use private permissions and are removed after operations.
- Compatibility code preserves existing connection IDs, credential entries, and download history during upgrades.
- The download browser uses a separate, nonpersistent WebKit data store.
- WebRTC signaling exchanges connection information; file contents travel over the peer connection.
- P2P uses STUN without TURN relays. Restrictive NAT or firewall configurations can prevent a connection.
- The web receiver uses external scripts and styles under a strict Content Security Policy.

## Project structure

| Path | Purpose |
|---|---|
| `DownDone/` | SwiftUI macOS application and services |
| `DownDone.xcodeproj/` | Xcode project and package resolution |
| `Server/signaling/` | WebRTC signaling, STUN service, and browser receiver |
| `Tools/` | Standalone verification and integration utilities |
| `scripts/` | Build, packaging, and verification scripts |
| `Vendor/bundled-components.json` | Third-party component provenance and hashes |
| `Vendor/LICENSES/` | Third-party license texts and notices |

## Third-party components

DownDone uses rclone, aria2, yt-dlp, FFmpeg/FFprobe, QuickJS-NG, Sparkle, libdatachannel, and OpenSSL. These components retain their respective licenses. License texts and third-party notices are included in the macOS bundle under `Contents/Resources/LICENSES/`; provenance and source links are recorded in the component manifest. Distribution must comply with the applicable licenses, including the GPL terms of bundled components.
