# DownDone

![DownDone home screen](assets/home-screen.jpg)

A desktop app for downloads, cloud storage, and direct file sharing — available for **macOS and Windows**.

[Downloads and release notes](https://github.com/nedkovsky/downdone/releases)

## What you can do

| Task | How DownDone helps | Available on |
|---|---|---|
| Download from cloud storage | Browse connected accounts and download selected files or whole folders. | macOS, Windows |
| Manage downloads | Follow progress in one queue, retry failed downloads, and revisit completed downloads in history. | macOS, Windows |
| Send files to a nearby computer | Transfer files and folders directly between Macs and Windows PCs on the same network, with encryption. | macOS, Windows |
| Download a file by link | Paste an HTTP/HTTPS link and save the file to your computer. Supported public cloud links also work without connecting an account. | macOS |
| Save video or audio | Choose video quality and format, save an audio track, or download a supported playlist. | macOS |
| Download torrents | Open a magnet link or `.torrent` file and choose which files to download. | macOS |
| Share through a link | Create a one-time link so someone can receive your files in their browser without installing DownDone. Keep the sending app open during the transfer. | macOS |

Pause and resume are available where the download engine and source support them.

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

## Supported cloud storage

<img src="assets/providers/google-drive.png" width="20" height="20" alt=""> **Google Drive™** · <img src="assets/providers/dropbox.png" width="20" height="20" alt=""> **Dropbox** · <img src="assets/providers/cloud.svg" width="20" height="20" alt=""> **OneDrive** · <img src="assets/providers/yandex-disk.png" width="20" height="20" alt=""> **Yandex Disk**

Google Drive requires your own OAuth client; Dropbox and OneDrive authorize through rclone's OAuth clients in your browser, and Yandex Disk uses an OAuth token. The Yandex Disk integration uses Yandex technology.

[Privacy Policy](PRIVACY.md) · [Third-party names and trademarks](TRADEMARKS.md) · [Component licenses](Vendor/LICENSES/).
