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
      <p>Open a magnet link or a .torrent file and select the files you want. Peer encryption and anonymous mode are enabled by default.</p>
      <sub>macOS · Windows</sub>
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <h3>💻 Share files &amp; notes on your local network</h3>
      <p>Transfer files and <a href="#quick-notes">shared Quick Notes</a> between Macs and Windows PCs with encryption, share with a phone over Wi-Fi using a QR code, or <a href="#receive-files-over-ftp">receive uploads over FTP</a> from cameras and other devices.</p>
      <sub>macOS · Windows</sub>
    </td>
    <td width="50%" valign="top">
      <h3>🔗 Share with any device that has a compatible browser</h3>
      <p>Create a one-time link. Recipients on computers, phones, and tablets can download in their browser without installing DownDone. Keep the sending app open during the transfer.</p>
      <sub>macOS · Windows</sub>
    </td>
  </tr>
</table>

Follow progress in one queue, retry failed downloads, and revisit completed downloads in history. Pause and resume are available where the download engine and source support them.

## Getting started

- **macOS:** requires macOS 15+ on Apple Silicon or Intel. [Intel builds](https://github.com/nedkovsky/downdone/releases/latest/download/DownDone-macOS-x86_64.dmg) require manual updates. Open the DMG and drag DownDone to Applications. The interface supports 17 languages.
- **Windows:** launch the application and install missing tools from **Settings → Components**. Updates are available in **Settings → Updates**.

The macOS app includes its download engines; Homebrew and Python setup are not required. Open **Storages → Add Storage** to connect a cloud account, or **Share** to transfer files to nearby devices.

### Install from Terminal or PowerShell

**macOS (Apple Silicon)** · Download and open the DMG in Terminal, then drag DownDone to Applications.

```sh
work_dir="$(mktemp -d)" &&
curl --fail --location --output "$work_dir/DownDone-macOS-arm64.dmg" \
  "https://github.com/nedkovsky/downdone/releases/latest/download/DownDone-macOS-arm64.dmg" &&
  open "$work_dir/DownDone-macOS-arm64.dmg"
```

**Windows (x64)** · Download and start the setup wizard in PowerShell, then follow the prompts.

```powershell
& {
    $installer = Join-Path $env:TEMP ("DownDone-" + [Guid]::NewGuid().ToString("N") + ".exe")
    $url = "https://github.com/nedkovsky/downdone/releases/latest/download/DownDone-Windows-x64-setup.exe"
    Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $installer -ErrorAction Stop
    Start-Process -FilePath $installer -Wait
}
```

### Transfer files with a phone

Install DownDone on your Mac or Windows PC and use Safari on iPhone or a modern browser such as Chrome on Android. The phone needs no DownDone app.

1. On the same trusted Wi-Fi network, choose **Connect phone (QR)** from **Share → Nearby Devices**, the macOS menu bar, or the Windows system tray, then scan the code with your phone.
2. To send to the phone, select files or folders in DownDone and click **Send** beside the phone. Folders and batches download as a ZIP.
3. To send to the computer, select photos or files in the phone’s browser and accept the transfer in DownDone.

To send a file over the internet, use **Create Link** in Share. The recipient can open the link in a compatible browser on a computer, phone, or tablet.

### Quick Notes

Share short text notes, links, commands, or codes across devices on your local network right inside **Share**:

- Create up to **5 notes** (up to 5,000 characters each) with one-click copy.
- Notes persist across sessions until you delete them manually and sync automatically across Macs and Windows PCs running DownDone on the same network over DownDone’s encrypted LAN channel.
- Phones connected via **Connect phone (QR)** can also view, copy, add, and delete the same Quick Notes directly in the browser.

### Receive files over FTP

DownDone receives FTP uploads from cameras, computers, and other devices on your local network.

1. In **Share → FTP** on macOS or Windows, choose **Start FTP** and select where to save incoming files.
2. Choose **FTP** on your device and enter the server address, port **2121**, username, and password shown in DownDone. Use **/** as the remote folder. Active and passive modes are supported.
3. Start the upload on your device. DownDone saves the files to the folder shown under **Save to**. **Change Folder** sets the destination for new uploads while FTP is running.

When you first start FTP, DownDone generates a six-digit PIN and saves it in macOS Keychain or Windows Credential Manager. Use **Change Password** to set your own. Connected clients need to sign in again after their current uploads finish.

Some cameras can upload each new photo as you shoot. On the Sony A7C R, enable **Auto FTP Transfer** after connecting it to DownDone. [Sony’s setup guide](https://helpguide.sony.net/di/ftp_2370/v1/en/contents/auto_transfer.html).

## Security

- Cloud credentials use system storage: **macOS Keychain** or **Windows Credential Manager**.
- Computer-to-computer transfers and one-time internet links use encryption. QR phone transfers use unencrypted HTTP on the local network. One-time internet sharing does not upload file contents to the signaling server.
- FTP sends files and credentials without encryption. Enable it on a trusted local network.
- BitTorrent requires encrypted peer connections and masks client details by default. Peers can still see your IP address. Both settings are available under **BitTorrent → Network & Privacy**.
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
