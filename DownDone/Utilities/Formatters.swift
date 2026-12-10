import AppKit
import Foundation
import UniformTypeIdentifiers

enum FileSizeFormatter {
    static func string(for bytes: Int64) -> String {
        guard bytes > 0 else { return L10n.t("0 bytes") }
        return bytes.formatted(.byteCount(style: .file).locale(L10n.locale))
    }
}

enum ItemCountFormatter {
    static func string(_ count: Int) -> String {
        L10n.plural("%lld items", count: count, defaultOne: "%lld item", defaultOther: "%lld items")
    }
}

extension Date {
    var listDisplayString: String {
        formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(L10n.locale))
    }
}

/// Binary download progress formatting (KiB, MiB, GiB).
enum DownloadFormatter {
    static func bytes(_ value: Int64?) -> String? {
        guard let value, value >= 0 else { return nil }
        if value < 1024 { return "\(value) B" }

        let units = ["KiB", "MiB", "GiB", "TiB", "PiB"]
        var amount = Double(value) / 1024
        var unitIndex = 0
        while amount >= 1024 && unitIndex < units.count - 1 {
            amount /= 1024
            unitIndex += 1
        }
        return String(format: "%.1f %@", locale: L10n.locale, amount, units[unitIndex])
    }

    /// Network speeds use decimal bits per second (Kbit/s, Mbit/s, Gbit/s),
    /// while file sizes and progress stay binary (KiB, MiB, GiB).
    static func speed(_ bytesPerSecond: Double?) -> String? {
        guard let bytesPerSecond, bytesPerSecond > 0, bytesPerSecond.isFinite else { return nil }
        let bits = bytesPerSecond * 8
        if bits < 1_000_000 {
            return String(format: "%.0f Kbit/s", locale: L10n.locale, bits / 1_000)
        }
        if bits < 1_000_000_000 {
            return String(format: "%.1f Mbit/s", locale: L10n.locale, bits / 1_000_000)
        }
        return String(format: "%.2f Gbit/s", locale: L10n.locale, bits / 1_000_000_000)
    }

    static func eta(_ seconds: TimeInterval?) -> String? {
        guard let seconds, seconds.isFinite, seconds >= 0 else { return nil }
        let wholeSeconds = Int(seconds.rounded())
        if wholeSeconds < 60 {
            return wholeSeconds <= 1
                ? L10n.t("less than a minute")
                : L10n.f("%lld s", wholeSeconds)
        }

        let minutes = wholeSeconds / 60
        if minutes < 60 { return L10n.f("%lld min", minutes) }

        let hours = minutes / 60
        let remainder = minutes % 60
        return remainder == 0
            ? L10n.f("%lld h", hours)
            : L10n.f("%lld h %lld min", hours, remainder)
    }

    static func percent(_ progress: Double?) -> String? {
        guard let progress, progress.isFinite else { return nil }
        return "\(Int((min(1, max(0, progress)) * 100).rounded()))%"
    }

    static func progressDetails(for job: DownloadJob) -> String {
        var parts: [String] = []

        if let downloaded = bytes(job.bytesDownloaded) {
            if let total = bytes(job.displayTotalBytes) {
                parts.append("\(downloaded) / \(total)")
            } else {
                parts.append(downloaded)
            }
        }

        if let speed = speed(job.speed) {
            parts.append(speed)
        }

        if let eta = eta(job.eta), let progress = job.progress, progress < 1 {
            parts.append(eta)
        }

        return parts.isEmpty ? L10n.t("Waiting for rclone data…") : parts.joined(separator: " · ")
    }
}

/// Native Finder file type icons, cached by UTType.
@MainActor
enum FileIconProvider {
    private static var cache: [String: NSImage] = [:]

    static func icon(for item: RemoteFile) -> NSImage {
        icon(forName: item.name, isDirectory: item.isDir, mimeType: item.mimeType)
    }

    static func icon(for item: StorageItem) -> NSImage {
        icon(forName: item.name, isDirectory: item.isDirectory, mimeType: item.mimeType)
    }

    static func icon(for job: DownloadJob) -> NSImage {
        icon(forName: job.name, isDirectory: job.isDirectory)
    }

    static func icon(forName name: String, isDirectory: Bool, mimeType: String? = nil) -> NSImage {
        let key: String
        let type: UTType

        if isDirectory {
            key = "public.folder"
            type = .folder
        } else {
            let fileExtension = (name as NSString).pathExtension
            if !fileExtension.isEmpty, let resolved = UTType(filenameExtension: fileExtension) {
                key = resolved.identifier
                type = resolved
            } else if let mimeType, let resolved = UTType(mimeType: mimeType) {
                key = resolved.identifier
                type = resolved
            } else {
                key = "public.data"
                type = .data
            }
        }

        if let cached = cache[key] {
            return cached
        }

        let icon = NSWorkspace.shared.icon(for: type)
        icon.size = NSSize(width: 32, height: 32)
        cache[key] = icon
        return icon
    }
}

/// Media duration formatting: 1:05, 1:02:03.
enum MediaDurationFormatter {
    static func string(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "—" }
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}
