import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct DecodedPreviewImage: Sendable {
    let encodedData: Data
    let mimeType: String
    let originalWidth: Int
    let originalHeight: Int
    let displayWidth: Int
    let displayHeight: Int
}

/// Extracts embedded JPEG previews from partial image/RAW headers (EXIF APP1 / TIFF IFD / RAW markers)
/// so large photos and camera RAW files can preview from a single bounded range read.
enum EmbeddedThumbnailExtractor {
    private static let minimumJPEGBytes = 1024

    static func extractJPEG(from data: Data) -> Data? {
        guard data.count >= minimumJPEGBytes else { return nil }

        // Collect all valid JPEG frames (SOI FF D8 FF ... EOI FF D9) within the buffer
        // and prefer the largest embedded preview frame. If the input itself is a complete JPEG
        // whose embedded EXIF thumbnail is also present, pick the largest candidate unless
        // the outer stream is incomplete/truncated.
        var candidates: [Data] = []
        let bytes = [UInt8](data)
        let count = bytes.count
        var index = 0

        while index + 3 < count {
            if bytes[index] == 0xFF && bytes[index + 1] == 0xD8 && bytes[index + 2] == 0xFF {
                if let endIndex = findJPEGEnd(in: bytes, startingAt: index) {
                    let frameLength = endIndex - index
                    if frameLength >= minimumJPEGBytes {
                        let slice = Data(bytes[index..<endIndex])
                        if hasValidJPEGDimensions(slice) {
                            candidates.append(slice)
                        }
                    }
                    index = endIndex
                    continue
                }
            }
            index += 1
        }

        // Prefer largest valid embedded thumbnail (>= 160px on longest side if available)
        return candidates.max(by: { $0.count < $1.count })
    }

    private static func findJPEGEnd(in bytes: [UInt8], startingAt start: Int) -> Int? {
        var i = start + 2
        let count = bytes.count
        while i + 1 < count {
            if bytes[i] == 0xFF && bytes[i + 1] == 0xD9 {
                return i + 2
            }
            // If we hit another nested SOI before EOI, skip inner first? No, inner EOI ends inner frame;
            // we allow scanning forward safely up to buffer end.
            i += 1
        }
        return nil
    }

    private static func hasValidJPEGDimensions(_ jpegData: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(jpegData as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else {
            return false
        }
        return w >= 64 && h >= 64 && (w * h) <= PreviewConstants.maxSourceImagePixels
    }
}

/// Thread-safe background image decoder using ImageIO.
/// Enforces EXIF orientation, 2560px max dimension, decompression bomb protection,
/// and first-frame extraction for multi-frame GIF/TIFF containers.
enum ImagePreviewDecoder {
    private static let maxDimensionLimit = 32_768

    static func decode(
        data: Data,
        expectedKind: PreviewMediaKind = .image,
        maxDimension: Int = PreviewConstants.maxPreviewDimension
    ) async throws -> DecodedPreviewImage {
        try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try decodeSync(data: data, expectedKind: expectedKind, maxDimension: maxDimension)
        }.value
    }

    static func decodeSync(
        data: Data,
        expectedKind: PreviewMediaKind = .image,
        maxDimension: Int = PreviewConstants.maxPreviewDimension
    ) throws -> DecodedPreviewImage {
        guard !data.isEmpty else {
            throw PreviewError.corruptedFile(L10n.t("The image file is empty."))
        }
        guard PreviewFormat.isActualFormatSafe(data: data, expectedKind: expectedKind) else {
            throw PreviewError.corruptedFile(L10n.t("The file does not contain a valid supported image."))
        }

        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary),
              CGImageSourceGetCount(source) > 0 else {
            throw PreviewError.corruptedFile(L10n.t("Could not decode the image."))
        }

        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions as CFDictionary) as? [CFString: Any]
        let rawWidth = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let rawHeight = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let orientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1

        if rawWidth <= 0 || rawHeight <= 0
            || rawWidth > maxDimensionLimit || rawHeight > maxDimensionLimit
            || Int64(rawWidth) * Int64(rawHeight) > Int64(PreviewConstants.maxSourceImagePixels) {
            throw PreviewError.corruptedFile(L10n.t("Image dimensions are invalid or exceed safety limits."))
        }

        // Orientations 5..8 transpose width and height
        let swapsAxes = (5...8).contains(orientation)
        let orientedWidth = swapsAxes ? rawHeight : rawWidth
        let orientedHeight = swapsAxes ? rawWidth : rawHeight

        let cappedMaxSide = max(64, min(maxDimension, max(orientedWidth, orientedHeight)))
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: cappedMaxSide,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceShouldCache: false
        ]

        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            throw PreviewError.corruptedFile(L10n.t("Could not render image preview."))
        }

        let hasAlpha = Self.imageHasAlpha(cgImage)
        let targetType = hasAlpha ? UTType.png : UTType.jpeg
        let encoded = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(encoded, targetType.identifier as CFString, 1, nil) else {
            throw PreviewError.corruptedFile(L10n.t("Could not encode preview image."))
        }
        let destProps: [CFString: Any] = hasAlpha
            ? [:]
            : [kCGImageDestinationLossyCompressionQuality: 0.88]
        CGImageDestinationAddImage(dest, cgImage, destProps as CFDictionary)
        guard CGImageDestinationFinalize(dest), encoded.length > 0 else {
            throw PreviewError.corruptedFile(L10n.t("Could not encode preview image."))
        }

        return DecodedPreviewImage(
            encodedData: encoded as Data,
            mimeType: hasAlpha ? "image/png" : "image/jpeg",
            originalWidth: orientedWidth,
            originalHeight: orientedHeight,
            displayWidth: cgImage.width,
            displayHeight: cgImage.height
        )
    }

    private static func imageHasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast:
            return true
        case .none, .noneSkipFirst, .noneSkipLast, .alphaOnly:
            return false
        @unknown default:
            return false
        }
    }
}
