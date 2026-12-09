import AppKit
import Combine
import Foundation
import SwiftUI

@MainActor
final class AppTrayController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static weak var shared: AppTrayController?

    var closeBehavior: CloseBehavior = CloseBehavior.load()
    var onClosePromptRequested: (() -> Void)?
    /// Файлы и URL, открытые через Finder/LaunchServices. Обязательно
    /// реализуем application(_:open:): иначе AppKit обрабатывает odoc сам и
    /// закрывает единственное окно SwiftUI.
    var onOpenURLs: (([URL]) -> Void)? {
        didSet {
            guard let onOpenURLs, !pendingOpenURLs.isEmpty else { return }
            let urls = pendingOpenURLs
            pendingOpenURLs.removeAll()
            onOpenURLs(urls)
        }
    }
    /// События открытия, пришедшие до появления ContentView (холодный старт).
    private var pendingOpenURLs: [URL] = []
    weak var lanShareManager: LANShareManager?
    weak var downloadManager: DownloadManager?

    private var statusItem: NSStatusItem?
    private var openMenuItem: NSMenuItem?
    private var phoneMenuItem: NSMenuItem?
    private var phonePanel: NSPanel?
    private var quitMenuItem: NSMenuItem?
    private weak var mainWindow: NSWindow?
    nonisolated(unsafe) private weak var forwardedWindowDelegate: NSWindowDelegate?
    private var isForceQuitting = false
    private var terminationReplyPending = false
    private var languageCancellable: AnyCancellable?

    override init() {
        super.init()
        Self.shared = self
    }

    // MARK: - NSApplicationDelegate

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.shared = self
        closeBehavior = CloseBehavior.load()
        setupStatusItem()
        observeLanguageChanges()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        showMainWindow()
        if let onOpenURLs {
            onOpenURLs(urls)
        } else {
            pendingOpenURLs.append(contentsOf: urls)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        isForceQuitting = true
        if terminationReplyPending {
            return .terminateLater
        }
        guard let downloadManager else {
            return .terminateNow
        }
        guard !downloadManager.activeJobs.isEmpty else {
            downloadManager.cancelAllImmediately()
            return .terminateNow
        }

        terminationReplyPending = true
        let replyBox = TerminationReplyBox(sender: sender)
        let timeoutTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            replyBox.replyOnce()
        }
        Task { @MainActor in
            await downloadManager.shutdownForTermination()
            timeoutTask.cancel()
            replyBox.replyOnce()
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    // MARK: - Window & Menu Bar Control

    func attachWindow(_ window: NSWindow) {
        mainWindow = window
        if window.delegate !== self {
            if let existingDelegate = window.delegate {
                forwardedWindowDelegate = existingDelegate
            }
            window.delegate = self
        }
    }

    func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        guard let window = resolvedMainWindow() else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
    }

    func hideToMenuBar() {
        guard let window = resolvedMainWindow() else { return }
        if let sheet = window.attachedSheet {
            window.endSheet(sheet)
        }
        window.orderOut(nil)
    }

    func quitCompletely() {
        isForceQuitting = true
        NSApp.terminate(nil)
    }

    func refreshMenuTitles() {
        openMenuItem?.title = L10n.t("Open DownDone")
        phoneMenuItem?.title = L10n.t("Connect phone (QR)")
        quitMenuItem?.title = L10n.t("Quit DownDone")
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if sender === phonePanel { return true }
        if isForceQuitting {
            return true
        }

        let currentBehavior = CloseBehavior.load()
        closeBehavior = currentBehavior

        switch currentBehavior {
        case .minimizeToTray:
            sender.orderOut(nil)
            return false
        case .quit:
            quitCompletely()
            return true
        case .ask:
            if let onClosePromptRequested {
                onClosePromptRequested()
                return false
            }
            sender.orderOut(nil)
            return false
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow, window === phonePanel {
            phonePanel = nil
            lanShareManager?.closeTrayPhoneSharing()
        } else {
            forwardedWindowDelegate?.windowWillClose?(notification)
        }
    }

    // MARK: - Delegate Forwarding

    nonisolated override func responds(to aSelector: Selector!) -> Bool {
        if super.responds(to: aSelector) {
            return true
        }
        if let forwarded = forwardedWindowDelegate, forwarded !== self {
            return forwarded.responds(to: aSelector)
        }
        return false
    }

    nonisolated override func forwardingTarget(for aSelector: Selector!) -> Any? {
        if let forwarded = forwardedWindowDelegate, forwarded !== self, forwarded.responds(to: aSelector) {
            return forwarded
        }
        return super.forwardingTarget(for: aSelector)
    }

    // MARK: - Private

    private func setupStatusItem() {
        guard statusItem == nil else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = makeStatusBarIcon()
            button.imageScaling = .scaleProportionallyDown
            button.toolTip = "DownDone"
        }

        let menu = NSMenu()
        let openItem = NSMenuItem(
            title: L10n.t("Open DownDone"),
            action: #selector(handleOpenDownDone),
            keyEquivalent: ""
        )
        openItem.target = self
        menu.addItem(openItem)

        let phoneItem = NSMenuItem(
            title: L10n.t("Connect phone (QR)"),
            action: #selector(handleConnectPhone),
            keyEquivalent: ""
        )
        phoneItem.target = self
        menu.addItem(phoneItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: L10n.t("Quit DownDone"),
            action: #selector(handleQuitDownDone),
            keyEquivalent: ""
        )
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        statusItem = item
        openMenuItem = openItem
        phoneMenuItem = phoneItem
        quitMenuItem = quitItem
    }

    private func observeLanguageChanges() {
        languageCancellable = LocalizationManager.shared.$effectiveLanguageCode
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.refreshMenuTitles()
            }
    }

    private func makeStatusBarIcon() -> NSImage {
        let targetSize = NSSize(width: 18, height: 18)

        if let template = NSImage(named: "TrayIconTemplate") {
            template.size = targetSize
            template.isTemplate = true
            return template
        }

        if let url = Bundle.main.url(forResource: "TrayIconTemplate@2x", withExtension: "png")
            ?? Bundle.main.url(forResource: "TrayIconTemplate", withExtension: "png"),
           let template = NSImage(contentsOf: url) {
            template.size = targetSize
            template.isTemplate = true
            return template
        }

        let fallback = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: "DownDone")
            ?? NSImage(size: targetSize)
        fallback.size = targetSize
        fallback.isTemplate = true
        return fallback
    }

    private func resolvedMainWindow() -> NSWindow? {
        if let mainWindow {
            return mainWindow
        }
        return NSApp.windows.first { window in
            window.canBecomeMain && !(window is NSPanel)
        }
    }

    @objc private func handleOpenDownDone() {
        showMainWindow()
    }

    @objc private func handleConnectPhone() {
        guard let lanShareManager else { return }
        if phonePanel == nil {
            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 410, height: 360),
                styleMask: [.titled, .closable, .utilityWindow],
                backing: .buffered,
                defer: false
            )
            panel.title = L10n.t("Connect phone (QR)")
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            panel.delegate = self
            panel.contentViewController = NSHostingController(
                rootView: TrayPhoneShareView()
                    .environmentObject(lanShareManager)
                    .environmentObject(LocalizationManager.shared)
            )
            panel.center()
            phonePanel = panel
        }
        lanShareManager.startMobileSharing(fromTray: true)
        NSApp.activate(ignoringOtherApps: true)
        phonePanel?.makeKeyAndOrderFront(nil)
    }

    @objc private func handleQuitDownDone() {
        quitCompletely()
    }
}

@MainActor
private final class TerminationReplyBox {
    private var replied = false
    private let sender: NSApplication

    init(sender: NSApplication) {
        self.sender = sender
    }

    func replyOnce() {
        guard !replied else { return }
        replied = true
        sender.reply(toApplicationShouldTerminate: true)
    }
}
