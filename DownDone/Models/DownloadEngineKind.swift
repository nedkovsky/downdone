import Foundation

enum DownloadEngineKind: String, Codable, Hashable, Sendable, CaseIterable {
    case rclone
    case iCloudDrive = "icloudDrive"
    case publicHTTP
    case aria2
    case webkit
    case cloudPublic
    case ytdlp
    case torrent
    case p2pShare
    case lanShare
    case archiveExtract

    var title: String {
        switch self {
        case .rclone: "rclone"
        case .iCloudDrive: "iCloud Drive"
        case .publicHTTP: "HTTP/URLSession"
        case .aria2: "aria2"
        case .webkit: "WebKit"
        case .cloudPublic: L10n.t("Cloud public link")
        case .ytdlp: L10n.t("Video & audio (yt-dlp)")
        case .torrent: "BitTorrent (aria2)"
        case .p2pShare: L10n.t("Direct P2P Transfer")
        case .lanShare: L10n.t("LAN")
        case .archiveExtract: L10n.t("Archive Extraction")
        }
    }
}
