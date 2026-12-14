import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum SharedSpaceThumbnailError: Error, LocalizedError, Equatable, Sendable {
    case unreadableImage
    case unsupportedOrCorruptImage
    case exceedMaxBytes(Int, Int)

    var errorDescription: String? {
        switch self {
        case .unreadableImage:
            return "Unable to read image for thumbnail."
        case .unsupportedOrCorruptImage:
            return "Image format could not be decoded safely."
        case .exceedMaxBytes(let actual, let max):
            return "Generated thumbnail (\(actual) bytes) exceeds limit (\(max) bytes)."
        }
    }
}

struct SharedSpaceThumbnailResult: Equatable, Sendable {
    let jpegData: Data
    let width: Int
    let height: Int
    let sha256Hex: String
}

enum SharedSpaceThumbnailGenerator {
    static let qualityLadder: [Double] = [0.82, 0.70, 0.55, 0.40, 0.28]

    static func generateStrippedThumbnail(
        from imageURL: URL,
        maxSidePx: Int = SharedSpaceLimits.current.maxThumbnailSidePx,
        maxBytes: Int = SharedSpaceLimits.current.maxThumbnailBytes
    ) throws -> SharedSpaceThumbnailResult {
        guard let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil) else {
            throw SharedSpaceThumbnailError.unreadableImage
        }
        return try encodeStrippedJPEG(from: source, maxSidePx: maxSidePx, maxBytes: maxBytes)
    }

    static func generateStrippedThumbnail(
        from data: Data,
        maxSidePx: Int = SharedSpaceLimits.current.maxThumbnailSidePx,
        maxBytes: Int = SharedSpaceLimits.current.maxThumbnailBytes
    ) throws -> SharedSpaceThumbnailResult {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw SharedSpaceThumbnailError.unreadableImage
        }
        return try encodeStrippedJPEG(from: source, maxSidePx: maxSidePx, maxBytes: maxBytes)
    }

    private static func encodeStrippedJPEG(
        from source: CGImageSource,
        maxSidePx: Int,
        maxBytes: Int
    ) throws -> SharedSpaceThumbnailResult {
        let clampedSide = max(16, min(maxSidePx, SharedSpaceLimits.current.maxThumbnailSidePx))
        let clampedMaxBytes = max(1_024, min(maxBytes, SharedSpaceLimits.current.maxThumbnailBytes))
        let sideSteps = Array(Set([clampedSide, min(clampedSide, 224), min(clampedSide, 160), min(clampedSide, 96)]))
            .sorted(by: >)

        var lastByteCount = 0
        for side in sideSteps {
            let thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: side,
                kCGImageSourceShouldCache: false,
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
                throw SharedSpaceThumbnailError.unsupportedOrCorruptImage
            }

            for quality in qualityLadder {
                guard let mutableData = CFDataCreateMutable(nil, 0),
                      let destination = CGImageDestinationCreateWithData(
                          mutableData,
                          UTType.jpeg.identifier as CFString,
                          1,
                          nil
                      ) else {
                    throw SharedSpaceThumbnailError.unsupportedOrCorruptImage
                }
                // Pass only lossy quality so EXIF, GPS, IPTC, and TIFF metadata are never copied.
                let destProps: [CFString: Any] = [
                    kCGImageDestinationLossyCompressionQuality: quality,
                ]
                CGImageDestinationAddImage(destination, cgImage, destProps as CFDictionary)
                guard CGImageDestinationFinalize(destination) else {
                    throw SharedSpaceThumbnailError.unsupportedOrCorruptImage
                }
                let data = stripMetadataSegments(from: mutableData as Data)
                lastByteCount = data.count
                if data.count <= clampedMaxBytes {
                    let digest = SHA256.hash(data: data)
                    let hex = digest.map { String(format: "%02x", $0) }.joined()
                    return SharedSpaceThumbnailResult(
                        jpegData: data,
                        width: cgImage.width,
                        height: cgImage.height,
                        sha256Hex: hex
                    )
                }
            }
        }
        throw SharedSpaceThumbnailError.exceedMaxBytes(lastByteCount, clampedMaxBytes)
    }

    /// Removes APP1..APP15 JPEG marker segments (EXIF, GPS, XMP, IPTC, ICC) while preserving
    /// SOI, JFIF (APP0), SOF, DHT, DQT, SOS scan stream, and EOI.
    private static func stripMetadataSegments(from jpeg: Data) -> Data {
        guard jpeg.count >= 4, jpeg[0] == 0xFF, jpeg[1] == 0xD8 else {
            return jpeg
        }
        var output = Data([0xFF, 0xD8])
        var idx = 2
        while idx + 1 < jpeg.count {
            if jpeg[idx] != 0xFF {
                output.append(jpeg[idx...])
                break
            }
            while idx < jpeg.count && jpeg[idx] == 0xFF {
                idx += 1
            }
            guard idx < jpeg.count else { break }
            let marker = jpeg[idx]
            idx += 1
            // Standalone markers (TEM, RST0..RST7)
            if marker == 0x00 || (0xD0...0xD7).contains(marker) {
                output.append(contentsOf: [0xFF, marker])
                continue
            }
            // Start of Scan (SOS) or EOI: copy rest verbatim
            if marker == 0xDA || marker == 0xD9 {
                output.append(contentsOf: [0xFF, marker])
                if idx < jpeg.count {
                    output.append(jpeg[idx...])
                }
                break
            }
            guard idx + 1 < jpeg.count else { break }
            let segLen = (Int(jpeg[idx]) << 8) | Int(jpeg[idx + 1])
            guard segLen >= 2, idx + segLen <= jpeg.count else {
                output.append(contentsOf: [0xFF, marker])
                output.append(jpeg[idx...])
                break
            }
            let dropSegment = (0xE1...0xEF).contains(marker) || marker == 0xFE // APP1..APP15, COM
            if !dropSegment {
                output.append(contentsOf: [0xFF, marker])
                output.append(jpeg[idx..<(idx + segLen)])
            }
            idx += segLen
        }
        return output
    }
}
