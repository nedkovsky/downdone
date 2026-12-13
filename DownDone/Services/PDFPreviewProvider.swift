import Foundation
import PDFKit

struct InspectedPDFDocument: Sendable {
    let pageCount: Int
}

/// Validates and inspects PDF payloads on a background executor without running
/// embedded JavaScript or external actions.
enum PDFPreviewProvider {
    static func inspect(data: Data) async throws -> InspectedPDFDocument {
        try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try inspectSync(data: data)
        }.value
    }

    static func inspectSync(data: Data) throws -> InspectedPDFDocument {
        guard !data.isEmpty else {
            throw PreviewError.corruptedFile(L10n.t("The file does not contain a valid PDF document."))
        }
        guard PreviewFormat.isActualFormatSafe(data: data, expectedKind: .pdf) else {
            throw PreviewError.corruptedFile(L10n.t("The file does not contain a valid PDF document."))
        }
        guard let document = PDFDocument(data: data) else {
            throw PreviewError.corruptedFile(L10n.t("Could not open the PDF document. It may be corrupted."))
        }
        if document.isLocked {
            throw PreviewError.passwordProtected
        }
        if document.isEncrypted && !document.unlock(withPassword: "") {
            throw PreviewError.passwordProtected
        }
        let pages = document.pageCount
        guard pages > 0 else {
            throw PreviewError.corruptedFile(L10n.t("The PDF document has no readable pages."))
        }
        return InspectedPDFDocument(pageCount: pages)
    }
}
