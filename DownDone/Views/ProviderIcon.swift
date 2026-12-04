import AppKit
import SwiftUI

/// Provider marks keep their original colors; OneDrive uses a generic system cloud.
@MainActor
struct ProviderIcon: View {
    let providerID: ProviderID
    var size: CGFloat = 20
    var fallbackSystemImage: String = "externaldrive"

    private static let images: [String: NSImage] = {
        var images: [String: NSImage] = [:]
        for name in ["google-drive", "dropbox", "yandex-disk"] {
            if let url = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "providers"),
               let image = NSImage(contentsOf: url) {
                images[name] = image
            }
        }
        return images
    }()

    var body: some View {
        Group {
            if let image = Self.images[providerID.rawValue] {
                Image(nsImage: image)
                    .resizable()
                    .renderingMode(.original)
                    .scaledToFit()
                    .scaleEffect(providerID == .dropbox ? 1.45 : providerID == .googleDrive ? 1.1 : 1)
            } else {
                Image(systemName: providerID == .iCloudDrive ? "icloud" : providerID == .oneDrive ? "cloud" : fallbackSystemImage)
                    .font(.system(size: size * 0.85))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
