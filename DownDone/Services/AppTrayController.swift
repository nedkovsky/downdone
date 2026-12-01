import AppKit
import Combine
import Foundation

enum CloseBehavior: String, CaseIterable, Identifiable, Sendable {
    case ask = "ask"
    case minimizeToTray = "minimizeToTray"
    case quit = "quit"

    static let defaultsKey = "DownDone.closeBehavior"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ask: L10n.t("Ask every time")
        case .minimizeToTray: L10n.t("Hide to menu bar")
        case .quit: L10n.t("Quit")
        }
    }

    static func load(from defaults: UserDefaults = .standard) -> CloseBehavior {
        defaults.string(forKey: defaultsKey)
            .flatMap(Self.init(rawValue:)) ?? .ask
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }
}

@MainActor
final class AppTrayController: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static weak var shared: AppTrayController?

    var closeBehavior: CloseBehavior = CloseBehavior.load()
    var onClosePromptRequested: (() -> Void)?

    private var statusItem: NSStatusItem?
    private var openMenuItem: NSMenuItem?
    private var quitMenuItem: NSMenuItem?
    private weak var mainWindow: NSWindow?
    nonisolated(unsafe) private weak var forwardedWindowDelegate: NSWindowDelegate?
    private var isForceQuitting = false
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

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        isForceQuitting = true
        return .terminateNow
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
        quitMenuItem?.title = L10n.t("Quit DownDone")
    }

    // MARK: - NSWindowDelegate

    func windowShouldClose(_ sender: NSWindow) -> Bool {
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
        let source = NSApp.applicationIconImage
            ?? NSImage(named: NSImage.applicationIconName)
            ?? NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: "DownDone")
            ?? NSImage(size: targetSize)

        let icon = NSImage(size: targetSize, flipped: false) { rect in
            NSGraphicsContext.current?.imageInterpolation = .high
            source.draw(
                in: rect,
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0,
                respectFlipped: true,
                hints: [.interpolation: NSNumber(value: NSImageInterpolation.high.rawValue)]
            )
            return true
        }
        icon.size = targetSize
        icon.isTemplate = false
        return icon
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

    @objc private func handleQuitDownDone() {
        quitCompletely()
    }
}
