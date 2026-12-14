import SwiftUI

@main
struct DownDoneApp: App {
    @NSApplicationDelegateAdaptor(AppTrayController.self) private var trayController
    @StateObject private var appModel = AppModel()
    @StateObject private var updater = AppUpdater()
    @StateObject private var localization = LocalizationManager.shared

    var body: some Scene {
        Window("DownDone", id: "main") {
            ContentView()
                .environmentObject(appModel)
                .environmentObject(appModel.accountManager)
                .environmentObject(appModel.downloads)
                .environmentObject(appModel.shareManager)
                .environmentObject(appModel.sharedSpacesManager)
                .environmentObject(appModel.lanShareManager)
                .environmentObject(appModel.torrentShareManager)
                .environmentObject(appModel.previewService)
                .environmentObject(updater)
                .environmentObject(localization)
                .environment(\.locale, localization.locale)
                .onAppear {
                    appModel.themePreference.applyToApplication()
                }
                .onChange(of: appModel.themePreference) { _, newValue in
                    newValue.applyToApplication()
                }
                .frame(minWidth: 360, minHeight: 360)
        }
        .defaultSize(width: 920, height: 600)
        .windowResizability(.contentMinSize)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button(L10n.t("About DownDone")) {
                    NSApplication.shared.orderFrontStandardAboutPanel(options: [
                        .applicationVersion: updater.currentVersionString,
                        .version: ""
                    ])
                }
            }
            CommandMenu(L10n.t("Navigation")) {
                Button(L10n.t("Back")) {
                    appModel.goBack()
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!appModel.canGoBack)

                Button(L10n.t("Home")) {
                    appModel.goHome()
                }

                Button(L10n.t("Download by Link…")) {
                    appModel.openLinkSheet()
                }

                Button(L10n.t("Open Torrent File…")) {
                    appModel.chooseTorrentFile()
                }

                Divider()

                Button(L10n.t("Completed")) {
                    appModel.navigate(to: .completedDownloads)
                }

                Button(L10n.t("Share")) {
                    appModel.navigate(to: .share)
                }

                Menu(L10n.t("Storages")) {
                    Button(L10n.t("All Storages")) {
                        appModel.navigate(to: .storages)
                    }

                    if !appModel.storageConnections.isEmpty {
                        Divider()
                        ForEach(appModel.storageConnections) { connection in
                            Button(connection.displayName) {
                                appModel.openStorage(connection)
                            }
                        }
                    }

                    Divider()

                    Button(L10n.t("Add Storage…")) {
                        appModel.navigate(to: .addStorage)
                    }
                }

                Divider()

                Button(L10n.t("Settings")) {
                    appModel.navigate(to: .settings)
                }
            }
        }
    }
}
