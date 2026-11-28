# DownDone

A macOS app for downloading files, video, audio, and torrents, browsing cloud storage, and sharing files directly.

**macOS 15+ · Apple Silicon · 17 languages**

[Releases](https://github.com/nedkovsky/downdone/releases)

## Features

- HTTP/HTTPS downloads with pause, resume, and a queue.
- Video and audio downloads with quality and format selection.
- Magnet links and `.torrent` files with individual file selection.
- Google Drive, Dropbox, OneDrive, and Yandex Disk connections.
- Encrypted file sharing over one-time links or the local network, with a browser receiver.

Download engines are included in the macOS app. No Homebrew or Python setup is needed. Cloud credentials are stored in macOS Keychain.

<details>
<summary>Build from source</summary>

Requires Xcode with Swift 6 support. Restore helper binaries using the [component manifest](Vendor/bundled-components.json) before building.

```sh
xcodebuild -project DownDone.xcodeproj -scheme DownDone \
  -configuration Debug -derivedDataPath build build

scripts/run-verify.sh
```

</details>

Third-party licenses and notices: [Vendor/LICENSES](Vendor/LICENSES/).
