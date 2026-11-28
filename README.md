# DownDone

![DownDone home screen](assets/home-screen.jpg)

A desktop app for downloads, cloud storage, and direct file sharing — available for **macOS and Windows**.

[Downloads and release notes](https://github.com/nedkovsky/downdone/releases)

## Platforms and features

The Windows build is working and currently focuses on cloud downloads and local file sharing. Feature availability differs between platforms.

| Feature | macOS | Windows |
|---|---|---|
| Cloud browsing and downloads | Yes | Yes |
| Download queue and history | Yes | Yes |
| Encrypted local file sharing | Yes | Yes |
| Direct HTTP/HTTPS downloads | Yes | Not yet |
| Video and audio downloads | Yes | Not yet |
| Magnet links and `.torrent` files | Yes | Not yet |
| One-time sharing links with browser receiving | Yes | Not yet |

Connect <img src="assets/providers/google-drive.png" width="20" height="20" alt=""> **Google Drive™**, <img src="assets/providers/dropbox.png" width="20" height="20" alt=""> **Dropbox**, <img src="assets/providers/cloud.svg" width="20" height="20" alt=""> **OneDrive**, or <img src="assets/providers/yandex-disk.png" width="20" height="20" alt=""> **Yandex Disk**.

Google Drive requires your own OAuth client; Dropbox and OneDrive authorize through rclone's OAuth clients in your browser, and Yandex Disk uses an OAuth token. The Yandex Disk integration uses Yandex technology.

On macOS, downloads support pause and resume where the source and engine allow it. Media links offer quality and format selection; torrents support individual file selection.

## Getting started

- **macOS:** requires macOS 15+ on Apple Silicon. Open the DMG and drag DownDone to Applications. The interface supports 17 languages.
- **Windows:** launch the application and install missing tools from **Settings → Components**.

The macOS app includes its download engines; Homebrew and Python setup are not required. Open **Storages → Add Storage** to connect a cloud account, or **Share** to transfer files to nearby devices.

## Security

- Cloud credentials use system storage: **macOS Keychain** or **Windows Credential Manager**.
- Direct file transfers are encrypted between devices. One-time internet sharing does not upload file contents to the signaling server.
- Bundled macOS components are checked against pinned SHA-256 hashes, and macOS app updates require verified digital signatures.

Internet sharing requires a direct peer connection; restrictive networks can prevent it.

<details>
<summary>Build from source</summary>

The macOS app requires Xcode with Swift 6. Restore helper binaries using the [component manifest](Vendor/bundled-components.json), then run:

```sh
xcodebuild -project DownDone.xcodeproj -scheme DownDone \
  -configuration Debug -derivedDataPath build build

scripts/run-verify.sh
```

Windows builds use Rust and Tauri.

</details>

[Privacy Policy](PRIVACY.md) · [Third-party names and trademarks](TRADEMARKS.md) · [Component licenses](Vendor/LICENSES/).
