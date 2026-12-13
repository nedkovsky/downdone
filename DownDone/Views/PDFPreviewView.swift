import AppKit
import PDFKit
import SwiftUI

/// Hardened PDFView subclass that blocks all active URL/launch/remote/script actions
/// while allowing safe local in-document page navigation and zooming.
final class SafePDFView: PDFView {
    var onDoubleClickToggleZoom: (() -> Void)?

    override func perform(_ action: PDFAction) {
        if action is PDFActionGoTo {
            super.perform(action)
            return
        }
        if let named = action as? PDFActionNamed {
            switch named.name {
            case .nextPage, .previousPage, .firstPage, .lastPage, .goBack, .goForward, .zoomIn, .zoomOut:
                super.perform(action)
            default:
                return
            }
        }
        // Block PDFActionURL, PDFActionRemoteGoTo, PDFActionResetForm, launch/script actions.
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 {
            onDoubleClickToggleZoom?()
            return
        }
        super.mouseDown(with: event)
    }
}

struct PDFPreviewView: View {
    let data: Data
    let initialPageCount: Int?

    @State private var currentPage: Int = 1
    @State private var pageCount: Int = 1
    @State private var zoomScale: CGFloat = 1.0
    @State private var autoScales: Bool = true
    @State private var pdfError: String?
    @State private var coordinatorRef = PDFControllerProxy()

    var body: some View {
        VStack(spacing: 0) {
            if let pdfError {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                    Text(pdfError)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                PDFKitRepresentable(
                    data: data,
                    proxy: coordinatorRef,
                    autoScales: $autoScales,
                    zoomScale: $zoomScale,
                    onPageChanged: { page, total in
                        currentPage = page
                        pageCount = max(1, total)
                    },
                    onError: { message in
                        pdfError = message
                    }
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Divider()
                    .opacity(0.25)

                pdfToolbar
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial)
            }
        }
        .onAppear {
            pageCount = max(1, initialPageCount ?? 1)
        }
    }

    private var pdfToolbar: some View {
        HStack(spacing: 10) {
            Button {
                coordinatorRef.previousPage()
            } label: {
                Image(systemName: "chevron.up")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(currentPage <= 1)
            .help(L10n.t("Previous Page"))

            Text(L10n.f("Page %lld / %lld", Int64(currentPage), Int64(pageCount)))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

            Button {
                coordinatorRef.nextPage()
            } label: {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(currentPage >= pageCount)
            .help(L10n.t("Next Page"))

            Spacer()

            Button {
                coordinatorRef.zoomOut()
            } label: {
                Image(systemName: "minus.magnifyingglass")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(L10n.t("Zoom Out"))

            Button {
                coordinatorRef.toggleFit()
            } label: {
                Text(autoScales ? L10n.t("Fit") : "\(Int(round(zoomScale * 100)))%")
                    .font(.caption.monospacedDigit())
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(L10n.t("Toggle 100% / Fit"))

            Button {
                coordinatorRef.zoomIn()
            } label: {
                Image(systemName: "plus.magnifyingglass")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help(L10n.t("Zoom In"))
        }
    }
}

@MainActor
private final class PDFControllerProxy {
    weak var pdfView: SafePDFView?
    var fitHandler: (() -> Void)?

    func previousPage() {
        guard let pdfView, pdfView.canGoToPreviousPage else { return }
        pdfView.goToPreviousPage(nil)
    }

    func nextPage() {
        guard let pdfView, pdfView.canGoToNextPage else { return }
        pdfView.goToNextPage(nil)
    }

    func zoomIn() {
        guard let pdfView else { return }
        pdfView.autoScales = false
        pdfView.scaleFactor = min(6.0, pdfView.scaleFactor * 1.25)
    }

    func zoomOut() {
        guard let pdfView else { return }
        pdfView.autoScales = false
        pdfView.scaleFactor = max(0.25, pdfView.scaleFactor * 0.8)
    }

    func toggleFit() {
        fitHandler?()
    }
}

private struct PDFKitRepresentable: NSViewRepresentable {
    let data: Data
    let proxy: PDFControllerProxy
    @Binding var autoScales: Bool
    @Binding var zoomScale: CGFloat
    let onPageChanged: (Int, Int) -> Void
    let onError: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            autoScales: $autoScales,
            zoomScale: $zoomScale,
            onPageChanged: onPageChanged,
            onError: onError
        )
    }

    func makeNSView(context: Context) -> SafePDFView {
        let view = SafePDFView()
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.displaysAsBook = false
        view.autoScales = true
        view.backgroundColor = .clear
        proxy.pdfView = view
        proxy.fitHandler = { [weak view, weak coordinator = context.coordinator] in
            guard let view else { return }
            if view.autoScales {
                view.autoScales = false
                view.scaleFactor = 1.0
            } else {
                view.autoScales = true
            }
            coordinator?.syncScale(from: view)
        }
        view.onDoubleClickToggleZoom = proxy.fitHandler

        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.handlePageChange(_:)),
            name: .PDFViewPageChanged,
            object: view
        )
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(Coordinator.handleScaleChange(_:)),
            name: .PDFViewScaleChanged,
            object: view
        )

        context.coordinator.load(data: data, into: view)
        return view
    }

    func updateNSView(_ nsView: SafePDFView, context: Context) {
        if context.coordinator.lastLoadedData != data {
            context.coordinator.load(data: data, into: nsView)
        }
    }

    static func dismantleNSView(_ nsView: SafePDFView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
        nsView.document = nil
    }

    @MainActor
    final class Coordinator: NSObject {
        @Binding var autoScales: Bool
        @Binding var zoomScale: CGFloat
        let onPageChanged: (Int, Int) -> Void
        let onError: (String) -> Void
        var lastLoadedData: Data?

        init(
            autoScales: Binding<Bool>,
            zoomScale: Binding<CGFloat>,
            onPageChanged: @escaping (Int, Int) -> Void,
            onError: @escaping (String) -> Void
        ) {
            self._autoScales = autoScales
            self._zoomScale = zoomScale
            self.onPageChanged = onPageChanged
            self.onError = onError
        }

        func load(data: Data, into view: SafePDFView) {
            lastLoadedData = data
            do {
                _ = try PDFPreviewProvider.inspectSync(data: data)
                guard let document = PDFDocument(data: data) else {
                    onError(PreviewError.corruptedFile("").localizedDescription)
                    return
                }
                view.document = document
                view.autoScales = true
                if let firstPage = document.page(at: 0) {
                    view.go(to: firstPage)
                }
                onPageChanged(1, document.pageCount)
                syncScale(from: view)
            } catch {
                view.document = nil
                onError(error.localizedDescription)
            }
        }

        func syncScale(from view: PDFView) {
            autoScales = view.autoScales
            zoomScale = view.scaleFactor
        }

        @objc func handlePageChange(_ notification: Notification) {
            guard let view = notification.object as? PDFView,
                  let doc = view.document else { return }
            let current: Int
            if let page = view.currentPage {
                current = doc.index(for: page) + 1
            } else {
                current = 1
            }
            onPageChanged(max(1, current), doc.pageCount)
        }

        @objc func handleScaleChange(_ notification: Notification) {
            guard let view = notification.object as? PDFView else { return }
            syncScale(from: view)
        }
    }
}
