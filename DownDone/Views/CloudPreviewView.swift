import AppKit
import SwiftUI

struct CloudPreviewView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var previewService: PreviewService

    var onToggleFullScreen: () -> Void = {}

    @State private var zoomScale: CGFloat = 1.0
    @State private var gestureZoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var gesturePanOffset: CGSize = .zero
    @State private var viewportSize: CGSize = CGSize(width: 800, height: 600)
    @State private var eventMonitor: Any?
    @State private var windowFullScreen = false

    private static let minZoom: CGFloat = 1.0
    private static let maxZoom: CGFloat = 10.0

    var body: some View {
        ZStack {
            backdropColor
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topHUD
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(.ultraThinMaterial)

                Divider()
                    .opacity(0.25)

                GeometryReader { geo in
                    contentArea(viewport: geo.size)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .onAppear { viewportSize = geo.size }
                        .onChange(of: geo.size) { _, newSize in
                            viewportSize = newSize
                        }
                }
            }
        }
        .foregroundStyle(colorScheme == .dark ? Color.white : Color.primary)
        .onAppear {
            resetTransform()
            installEventMonitor()
            syncWindowFullScreenState()
        }
        .onDisappear {
            removeEventMonitor()
        }
        .onChange(of: previewService.currentItem?.id) { _, _ in
            resetTransform()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            windowFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            windowFullScreen = false
        }
        .accessibilityElement(children: .contain)
    }

    private var backdropColor: Color {
        colorScheme == .dark
            ? Color.black.opacity(0.92)
            : Color(nsColor: .windowBackgroundColor).opacity(0.97)
    }

    // MARK: - Top HUD

    private var topHUD: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(previewService.currentItem?.name ?? L10n.t("Preview"))
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)

                HStack(spacing: 8) {
                    Text(indexCounterText)
                        .monospacedDigit()

                    if let sizeText = originalSizeText {
                        Text("•")
                        Text(sizeText)
                            .monospacedDigit()
                    }

                    if let resText = resolutionText {
                        Text("•")
                        Text(resText)
                            .monospacedDigit()
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            HStack(spacing: 6) {
                Button {
                    previewService.previous()
                } label: {
                    Image(systemName: "chevron.left")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!previewService.canGoPrevious)
                .help(L10n.t("Previous"))

                Button {
                    previewService.next()
                } label: {
                    Image(systemName: "chevron.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!previewService.canGoNext)
                .help(L10n.t("Next"))

                if isImageLoaded {
                    Divider()
                        .frame(height: 18)
                        .padding(.horizontal, 2)

                    Button {
                        adjustZoom(by: 0.8)
                    } label: {
                        Image(systemName: "minus.magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(zoomScale <= Self.minZoom + 0.01)
                    .help(L10n.t("Zoom Out"))

                    Button {
                        toggleActualSizeZoom()
                    } label: {
                        Text(zoomScale > 1.05 ? "Fit" : "100%")
                            .font(.caption.monospacedDigit())
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(L10n.t("Toggle 100% / Fit"))

                    Button {
                        adjustZoom(by: 1.25)
                    } label: {
                        Image(systemName: "plus.magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(zoomScale >= Self.maxZoom - 0.01)
                    .help(L10n.t("Zoom In"))
                }

                Divider()
                    .frame(height: 18)
                    .padding(.horizontal, 2)

                Button {
                    onToggleFullScreen()
                } label: {
                    Image(systemName: windowFullScreen
                          ? "arrow.down.right.and.arrow.up.left"
                          : "arrow.up.left.and.arrow.down.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(windowFullScreen ? L10n.t("Exit Full Screen") : L10n.t("Enter Full Screen"))

                Button {
                    previewService.downloadCurrentOriginal()
                } label: {
                    Label(L10n.t("Download Original"), systemImage: "arrow.down.circle")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(previewService.currentItem?.storageItem == nil && previewService.currentItem?.localURL == nil)

                Button {
                    previewService.close()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(L10n.t("Close"))
            }
        }
    }

    // MARK: - Content Area

    @ViewBuilder
    private func contentArea(viewport: CGSize) -> some View {
        switch previewService.state {
        case .idle:
            EmptyView()

        case .loading(let item):
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                Text(L10n.f("Loading preview for “%@”…", item.name))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

        case .needsConfirmation(let item, let size, _, let isEvicted):
            confirmationCard(item: item, size: size, isEvicted: isEvicted)

        case .failed(_, let message, _):
            VStack(spacing: 14) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 36))
                    .foregroundStyle(.secondary)
                Text(message)
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 440)
                HStack(spacing: 10) {
                    Button(L10n.t("Retry")) {
                        previewService.retryCurrent()
                    }
                    .buttonStyle(.borderedProminent)

                    if previewService.currentItem?.storageItem != nil {
                        Button(L10n.t("Download Original")) {
                            previewService.downloadCurrentOriginal()
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .padding(24)

        case .loaded(let doc):
            if doc.format == .pdf {
                VStack(spacing: 12) {
                    Image(systemName: "doc.richtext")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                    Text(doc.item.name)
                        .font(.headline)
                    Text(L10n.t("PDF viewer loading…"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } else if let nsImage = NSImage(data: doc.data) {
                imageCanvas(nsImage: nsImage, doc: doc, viewport: viewport)
            } else {
                Text(L10n.t("The file appears corrupted and cannot be previewed."))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func confirmationCard(item: PreviewableItem, size: Int64?, isEvicted: Bool) -> some View {
        VStack(spacing: 14) {
            Image(systemName: isEvicted ? "icloud.and.arrow.down" : "photo.badge.arrow.down")
                .font(.system(size: 36))
                .foregroundStyle(Color.accentColor)

            Text(item.name)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 420)

            let sizeLabel = size.map { FileSizeFormatter.string(for: $0) } ?? "—"
            Text(
                isEvicted
                    ? L10n.f("This iCloud Drive file (%@) is stored only in the cloud. Download it to preview?", sizeLabel)
                    : L10n.f("Previewing this file requires downloading %@. Load preview anyway?", sizeLabel)
            )
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 440)

            HStack(spacing: 10) {
                Button(L10n.t("Load Preview")) {
                    previewService.confirmLargeDownload()
                }
                .buttonStyle(.borderedProminent)

                if item.storageItem != nil {
                    Button(L10n.t("Download Original")) {
                        previewService.downloadCurrentOriginal()
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(24)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private func imageCanvas(nsImage: NSImage, doc: PreviewLoadedDocument, viewport: CGSize) -> some View {
        let effectiveScale = clampScale(zoomScale * gestureZoomScale)
        let effectiveOffset = CGSize(
            width: panOffset.width + gesturePanOffset.width,
            height: panOffset.height + gesturePanOffset.height
        )

        return Image(nsImage: nsImage)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(
                maxWidth: max(100, viewport.width - 32),
                maxHeight: max(100, viewport.height - 32)
            )
            .scaleEffect(effectiveScale)
            .offset(effectiveScale > 1.01 ? effectiveOffset : .zero)
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                MagnificationGesture()
                    .onChanged { value in
                        gestureZoomScale = value
                    }
                    .onEnded { value in
                        let updated = clampScale(zoomScale * value)
                        zoomScale = updated
                        gestureZoomScale = 1.0
                        if updated <= 1.01 {
                            panOffset = .zero
                        }
                    }
            )
            .simultaneousGesture(
                DragGesture()
                    .onChanged { value in
                        guard zoomScale * gestureZoomScale > 1.01 else { return }
                        gesturePanOffset = value.translation
                    }
                    .onEnded { value in
                        guard zoomScale > 1.01 else {
                            gesturePanOffset = .zero
                            return
                        }
                        panOffset = CGSize(
                            width: panOffset.width + value.translation.width,
                            height: panOffset.height + value.translation.height
                        )
                        gesturePanOffset = .zero
                    }
            )
            .onTapGesture(count: 2) {
                withAnimation(.easeInOut(duration: 0.18)) {
                    toggleActualSizeZoom()
                }
            }
            .animation(.easeOut(duration: 0.12), value: zoomScale)
    }

    // MARK: - Helpers & Event Monitoring

    private var isImageLoaded: Bool {
        if case .loaded(let doc) = previewService.state, doc.format != .pdf {
            return true
        }
        return false
    }

    private var indexCounterText: String {
        guard !previewService.items.isEmpty else { return "0 / 0" }
        return "\(previewService.currentIndex + 1) / \(previewService.items.count)"
    }

    private var originalSizeText: String? {
        if case .loaded(let doc) = previewService.state, let size = doc.originalSize {
            return FileSizeFormatter.string(for: size)
        }
        if let size = previewService.currentItem?.size {
            return FileSizeFormatter.string(for: size)
        }
        return nil
    }

    private var resolutionText: String? {
        guard case .loaded(let doc) = previewService.state,
              let w = doc.originalWidth,
              let h = doc.originalHeight,
              w > 0, h > 0 else {
            return nil
        }
        return "\(w) × \(h)"
    }

    private func toggleActualSizeZoom() {
        if zoomScale > 1.05 {
            resetTransform()
            return
        }
        zoomScale = actualPixelScale()
        panOffset = .zero
    }

    private func actualPixelScale() -> CGFloat {
        guard case .loaded(let doc) = previewService.state,
              let w = doc.originalWidth, let h = doc.originalHeight,
              w > 0, h > 0 else {
            return 2.0
        }
        let maxW = max(100, viewportSize.width - 32)
        let maxH = max(100, viewportSize.height - 32)
        let fitRatio = min(maxW / CGFloat(w), maxH / CGFloat(h), 1.0)
        guard fitRatio > 0 else { return 2.0 }
        return clampScale(max(2.0, 1.0 / fitRatio))
    }

    private func adjustZoom(by factor: CGFloat) {
        let next = clampScale(zoomScale * factor)
        zoomScale = next
        if next <= 1.01 {
            panOffset = .zero
        }
    }

    private func clampScale(_ value: CGFloat) -> CGFloat {
        min(Self.maxZoom, max(Self.minZoom, value))
    }

    private func resetTransform() {
        zoomScale = 1.0
        gestureZoomScale = 1.0
        panOffset = .zero
        gesturePanOffset = .zero
    }

    private func syncWindowFullScreenState() {
        windowFullScreen = NSApp.keyWindow?.styleMask.contains(.fullScreen) == true
    }

    private func installEventMonitor() {
        removeEventMonitor()
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .scrollWheel]) { event in
            guard previewService.isPresented else { return event }

            if event.type == .keyDown {
                // Ignore if user has modifier keys except Shift/none
                if event.keyCode == 53 { // Escape
                    previewService.close()
                    return nil
                }
                if event.keyCode == 49 { // Space
                    previewService.close()
                    return nil
                }
                if event.keyCode == 123 { // Left arrow
                    previewService.previous()
                    return nil
                }
                if event.keyCode == 124 { // Right arrow
                    previewService.next()
                    return nil
                }
            } else if event.type == .scrollWheel && isImageLoaded {
                let delta = event.scrollingDeltaY
                if abs(delta) > 0.01 {
                    let sensitivity: CGFloat = event.hasPreciseScrollingDeltas ? 0.008 : 0.05
                    let factor = max(0.75, min(1.35, 1.0 + delta * sensitivity))
                    adjustZoom(by: factor)
                    return nil
                }
            }
            return event
        }
    }

    private func removeEventMonitor() {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
            self.eventMonitor = nil
        }
    }
}
