# Security Policy

## Credentials

App-managed cloud credentials use macOS Keychain or Windows Credential Manager. Download engines may receive credentials through private temporary configurations while operating. Existing rclone configurations retain their own storage rules.

## File sharing

Computer-to-computer LAN transfers and internet sharing use encryption. Internet sharing uses signaling and STUN to establish a direct connection. The signaling server does not receive file contents. Peers can learn each other's network addresses, and restrictive networks can prevent a connection.

QR phone transfers use unencrypted HTTP on a local network. A one-time QR code pairs the phone with the desktop app, and the person at the computer approves incoming files. Use QR transfers on a trusted local network.

## Updates and components

Bundled macOS components are checked against pinned SHA-256 hashes. App updates on macOS and Windows require verified digital signatures. These checks do not guarantee that upstream software or downloaded content is free of vulnerabilities.

## GitHub feedback

You can leave bug reports, questions, and suggestions in [GitHub Issues](https://github.com/nedkovsky/downdone/issues). Include the app version and operating system when relevant. Feedback is voluntary; there is no guaranteed support period or response schedule.

For a potential security concern, post only a general description without exploit instructions. Do not publish tokens, cookies, private share links, personal data, sensitive logs, or working exploits in issues or comments.

DownDone does not automatically submit logs or reports. You choose whether to post and what to include.

See the [Privacy Policy](PRIVACY.md) for data handling, retention, and account permission controls.
