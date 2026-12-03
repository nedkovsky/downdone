# DownDone Privacy Policy

Last updated: 3 December 2026

DownDone is an independent desktop application maintained by denbych. The developer is responsible for how DownDone accesses and handles user data. This policy covers the macOS and Windows apps, the DownDone website, and the optional internet sharing service. Features differ between platforms. Project contact: [GitHub Issues](https://github.com/nedkovsky/downdone/issues).

## Cloud storage

You choose which accounts to connect. DownDone uses rclone on your computer to list folders and files and download the files you select. It processes file names, folder paths, sizes, identifiers and other metadata needed to display your storage and manage downloads. File contents are saved to the destination you choose. Cloud credentials and cloud file contents are not sent to the DownDone developer or signaling server by the cloud integration.

- Google Drive uses your own Desktop OAuth client and the `drive.readonly` permission, which allows viewing and downloading files throughout your authorized Drive. DownDone does not request permission to edit or delete Drive files.
- Dropbox and OneDrive currently use rclone's built-in OAuth clients. The provider's consent screen identifies that client and its requested permissions; it may show rclone rather than DownDone. DownDone uses the connection for browsing and downloading. Dropbox's shared client may request broader access than those features use. OneDrive requests read permissions and offline access; organization accounts may require administrator approval.
- Yandex Disk and other configured rclone connections use the credentials and permissions associated with the connection you provide.

Authorization takes place on the provider's website in your browser. DownDone does not ask for your cloud account password. OAuth tokens and saved OAuth client credentials use macOS Keychain or Windows Credential Manager for app-managed connections. Download engines may receive credentials in memory, process arguments or private temporary configuration files while operating. Connections imported from an existing rclone configuration remain subject to that configuration's storage and permissions.

## Local data and optional cookies

The app stores settings, connection metadata, download history, source URLs, file paths and transfer state locally. This data remains until you clear it or remove the corresponding app data; uninstalling the application may leave local data and system credential entries behind. Downloaded files remain where you saved them.

On macOS, you can optionally import cookies for supported media websites. The app filters them to the selected service, stores them in Keychain, and supplies them to the local download engine using private temporary files. These cookies are used to access that service at your request, not sent to the DownDone server. Use the app's cookie removal controls when you no longer need them.

## Direct transfers and the website

Local network sharing advertises a device name and connection information to nearby devices while discovery or receiving is enabled. Selected peers exchange transfer information and encrypted file data directly.

Pairing a phone by QR shares its browser label with the desktop app. The chosen file names and contents travel directly between the phone and computer over local HTTP. The phone's browser keeps a session identifier for reconnecting while the session is active.

Optional internet sharing uses a DownDone signaling server to establish a direct encrypted connection. The server processes IP addresses, connection times, session identifiers, authentication proofs and connection negotiation messages, including network addresses. It keeps session state in memory with expiration and cleanup. File contents and the link's fragment secret are not uploaded to that server. Peers and STUN servers can learn network addresses; no TURN relay is used. Receiving browsers may retain partial transfers in site storage for resuming until that storage is cleared.

The website and hosting infrastructure process normal request data, including IP addresses, requested paths, times and errors, for delivery, abuse prevention and troubleshooting. Server logs may retain this information according to the hosting configuration and log rotation. The public website does not require an access code. The site stores your chosen appearance (system, light or dark) in your browser. The site does not use advertising trackers or analytics cookies.

BitTorrent downloads connect to peers and trackers, which can see your IP address and information about the torrent you participate in. Direct and media downloads contact the source website and relevant media services.

## Updates, third parties and feedback

Update checks, app downloads and component installation contact the configured update host, GitHub and/or the relevant component publisher. Those services receive normal network request information. Automatic app update checks can be disabled in Settings → Updates; installing an app update requires your action. Cloud providers, source websites, peers and infrastructure services process data under their own policies. DownDone has no advertising, usage analytics or automatic crash-reporting service.

If you post an issue or comment on GitHub, its content, attachments, and your GitHub profile information are visible according to GitHub's settings and policies. The maintainer may use that information to understand the issue. Do not post passwords, tokens, private files, or other personal data in public reports. Posting is voluntary and does not guarantee a response.

## Use and sharing of Google data

DownDone uses Google data only to provide the browsing and downloading features you request. It does not sell Google data, use it for advertising, credit decisions or training generalized AI models, or make it available to the developer for human review. Data is transferred only as needed to provide your requested functionality, as required by law, or with your explicit consent. DownDone's use and transfer of information received from Google APIs adheres to the [Google API Services User Data Policy](https://developers.google.com/terms/api-services-user-data-policy), including its Limited Use requirements.

## Your controls

You can stop transfers, remove app-managed connections, clear download history, remove imported cookies and disable local receiving in the app. Removing a connection is separate from revoking its authorization at the provider. Imported rclone connections, downloaded files, backups and legacy credential entries may require separate removal. DownDone does not modify your existing rclone configuration when you remove an app-managed connection.

- [Google account connections](https://myaccount.google.com/connections)
- [Dropbox connected apps](https://www.dropbox.com/account/connected_apps)
- [Microsoft personal account permissions](https://account.live.com/consent/Manage)
- [Microsoft work or school apps](https://myapps.microsoft.com/)

Revoke access at the provider to invalidate an authorization, including any retained copies of its credentials. Clear the site's storage in your browser to remove browser transfer data and gate cookies. Privacy questions or requests relating to server data can be raised through [GitHub Issues](https://github.com/nedkovsky/downdone/issues); start with a general description and do not publish personal identifiers or private data. The developer cannot erase copies held by other peers or independent providers. Rights to access, correct, delete or object to processing may apply under your local law.

## Changes

Updates to this policy are published on this page with a revised date. Material changes to cloud data use require updated disclosure and, where required, renewed consent before that use begins.
