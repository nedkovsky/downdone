# DownDone

![Platforms: macOS and Windows](https://img.shields.io/badge/platforms-macOS%20%7C%20Windows-526475?style=flat-square)
[![License: MIT OR Apache-2.0](https://img.shields.io/badge/license-MIT%20OR%20Apache--2.0-3a7d44?style=flat-square)](#license-and-credits)

![DownDone home screen](assets/home-screen.jpg)

A desktop app for downloads, cloud storage, and direct file sharing — available for **macOS and Windows**.

[Downloads and release notes](https://github.com/nedkovsky/downdone/releases)

## Features

<table>
  <tr>
    <td width="50%" valign="top">
      <h3>📥 Download by link</h3>
      <p>Paste an HTTP/HTTPS link and save the file. Supported public cloud links also work without connecting an account.</p>
      <sub>macOS · Windows</sub>
    </td>
    <td width="50%" valign="top">
      <h3>☁️ Browse your clouds</h3>
      <p>Open your connected storage, browse folders, and choose files or whole folders to download.</p>
      <sub>macOS · Windows</sub>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>🎬 Save video &amp; audio</h3>
      <p>Choose video quality and format, save an audio track, or download a supported playlist.</p>
      <sub>macOS · Windows</sub>
    </td>
    <td width="50%" valign="top">
      <h3>🧲 Choose your torrent files</h3>
      <p>Open a magnet link or a .torrent file and select the files you want, without a separate torrent client.</p>
      <sub>macOS · Windows</sub>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>💻 Send to nearby devices</h3>
      <p>Send files and folders directly between Macs and Windows PCs with encryption, or scan a QR code to transfer files between your computer and phone over local Wi-Fi.</p>
      <sub>macOS · Windows</sub>
    </td>
    <td width="50%" valign="top">
      <h3>🔗 Share with a browser</h3>
      <p>Create a one-time link. The recipient downloads in their browser without installing DownDone; keep the sending app open during the transfer.</p>
      <sub>macOS · Windows</sub>
    </td>
  </tr>
</table>

Follow progress in one queue, retry failed downloads, and revisit completed downloads in history. Pause and resume are available where the download engine and source support them.

## Getting started

- **macOS:** requires macOS 15+ on Apple Silicon. Open the DMG and drag DownDone to Applications. The interface supports 17 languages.
- **Windows:** launch the application and install missing tools from **Settings → Components**. Updates are available in **Settings → Updates**.

The macOS app includes its download engines; Homebrew and Python setup are not required. Open **Storages → Add Storage** to connect a cloud account, or **Share** to transfer files to nearby devices.

### Transfer files with a phone

In DownDone 1.0.14 or later, open **Share → Nearby Devices → Connect phone (QR)**. Connect both devices to the same trusted local network and scan the code with your phone’s camera. Choose **Send** beside the connected phone on your computer, or choose photos and files in your phone’s browser and accept the transfer on your computer. Folders and batches sent to your phone are downloaded as a ZIP.

## Security

- Cloud credentials use system storage: **macOS Keychain** or **Windows Credential Manager**.
- Computer-to-computer transfers and one-time internet links use encryption. QR phone transfers use unencrypted HTTP on the local network. One-time internet sharing does not upload file contents to the signaling server.
- Bundled macOS components are checked against pinned SHA-256 hashes, and app updates on macOS and Windows require verified digital signatures.

Internet sharing requires a direct peer connection; restrictive networks can prevent it.

Read the [Security Policy](SECURITY.md) for credential handling and transfer security.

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

## License and credits

DownDone's original source code is available under [MIT](LICENSE-MIT) or [Apache-2.0](LICENSE-APACHE), at your option. Copyright © 2026 denbych and the DownDone contributors. See [NOTICE](NOTICE).

Bundled components and provider icons keep their own licenses and brand terms. The DownDone name and original logos are covered separately by the [branding policy](BRANDING.md).

[Security Policy](SECURITY.md) · [Privacy Policy](PRIVACY.md) · [Third-party names and trademarks](TRADEMARKS.md) · [Component licenses](Vendor/LICENSES/).
