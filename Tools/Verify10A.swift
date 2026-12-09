import AppKit
import Foundation

/// verify-10a: отдельная кнопка «Torrent…» в сайдбаре, изоляция от буфера
/// обмена, открытие выбранного .torrent и сохранение поведения «Вставить».
@main
struct Verify10A {
    @MainActor
    static func main() async {
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            print("\(condition ? "PASS" : "FAIL"): \(label)")
            if !condition { failures += 1 }
        }

        print("================================================================")
        print("— Сайдбар: «Вставить» и «Torrent…»")
        print("================================================================")

        check(SidebarLayout.insertTitle == "Paste",
              "1. «Вставить» сохранена")
        check(SidebarLayout.torrentTitle == "Torrent…",
              "2. «Torrent…» добавлена в секцию «Ссылка»")
        check(!SidebarLayout.torrentSystemImage.isEmpty,
              "3. У «Torrent…» есть SF Symbol")
        check(SidebarLayout.torrentIsNavigationItem == false,
              "4. «Torrent…» — действие, а не раздел")
        let destinations: [SidebarDestination] = [
            .activeDownloads, .completedDownloads, .storage(UUID()), .addStorage, .settings
        ]
        check(!destinations.contains(where: { $0.title == SidebarLayout.torrentTitle }),
              "5. «Torrent…» не участвует в выборе раздела")
        check(SidebarLayout.insertHelp.contains("⌘L")
                && SidebarLayout.torrentHelp.contains("⇧⌘O"),
              "6. Горячие клавиши отражены в подсказках")

        print("================================================================")
        print("— «Torrent…» не читает буфер и не открывает окно ссылки заранее")
        print("================================================================")

        let pasteboard = NSPasteboard.withUniqueName()
        let model = AppModel()
        let file = makeTorrentFile()
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }

        // Отмена диалога при HTTPS в буфере.
        model.torrentOpenPanel = { nil }
        pasteboard.clearContents()
        pasteboard.setString("https://example.com/file.zip", forType: .string)
        model.showingLinkSheet = false
        model.chooseTorrentFile()
        check(!model.showingLinkSheet
                && model.linkSheetSeedFileURL == nil
                && model.linkSheetSeedText == nil,
              "7. Отмена не открывает окно и не читает HTTPS из буфера")

        // Отмена при magnet в буфере.
        pasteboard.clearContents()
        pasteboard.setString("magnet:?xt=urn:btih:0000000000000000000000000000000000000000", forType: .string)
        model.showingLinkSheet = false
        model.chooseTorrentFile()
        check(!model.showingLinkSheet
                && model.linkSheetSeedFileURL == nil
                && model.linkSheetSeedText == nil,
              "8. Отмена не читает magnet из буфера")

        // Пустой буфер.
        pasteboard.clearContents()
        model.showingLinkSheet = false
        model.chooseTorrentFile()
        check(!model.showingLinkSheet && model.linkSheetSeedText == nil,
              "9. Пустой буфер не влияет на отмену")

        // Выбран корректный .torrent при HTTPS в буфере.
        pasteboard.clearContents()
        pasteboard.setString("https://example.com/file.zip", forType: .string)
        model.torrentOpenPanel = { file }
        model.showingLinkSheet = false
        model.chooseTorrentFile()
        // Лист открывается следующим тактом: окно должно успеть выйти вперёд.
        try? await Task.sleep(for: .milliseconds(300))
        check(model.showingLinkSheet
                && model.linkSheetSeedFileURL == file
                && model.linkSheetSeedText == nil,
              "10. Выбранный .torrent открывает существующее окно без буфера")

        // Выбран корректный .torrent при magnet в буфере.
        pasteboard.clearContents()
        pasteboard.setString("magnet:?xt=urn:btih:1111111111111111111111111111111111111111", forType: .string)
        model.showingLinkSheet = false
        model.chooseTorrentFile()
        try? await Task.sleep(for: .milliseconds(300))
        check(model.showingLinkSheet
                && model.linkSheetSeedFileURL == file
                && model.linkSheetSeedText == nil,
              "11. Magnet в буфере не подменяет выбранный файл")

        print("================================================================")
        print("— Корректный .torrent и поведение «Вставить»")
        print("================================================================")

        let viewModel = LinkDownloadViewModel(
            registry: ProviderRegistry(registerBuiltIns: false),
            torrentPolicy: .debugForTesting
        )
        viewModel.loadTorrentFile(file)
        check(viewModel.phase == .resolved
                && viewModel.torrentMetadata != nil
                && viewModel.torrentSelectedCount == 1,
              "12. Выбранный .torrent разобран локально")
        check(viewModel.canDownload,
              "13. Кнопка «Скачать» доступна после выбора файла")

        model.showingLinkSheet = false
        model.torrentOpenPanel = nil
        pasteboard.clearContents()
        let magnet = "magnet:?xt=urn:btih:2222222222222222222222222222222222222222&dn=FromClipboard"
        pasteboard.setString(magnet, forType: .string)
        model.openLinkSheet(from: pasteboard)
        check(model.showingLinkSheet
                && model.linkSheetSeedText == magnet
                && model.linkSheetSeedFileURL == nil,
              "14. «Вставить» по-прежнему подставляет magnet")
        check(model.selection == nil || model.selection != .settings,
              "15. «Вставить» не переключает раздел")

        model.showingLinkSheet = false
        pasteboard.clearContents()
        pasteboard.setString("https://example.com/page", forType: .string)
        model.openLinkSheet(from: pasteboard)
        check(model.linkSheetSeedText == "https://example.com/page",
              "16. «Вставить» по-прежнему подставляет HTTPS")

        model.showingLinkSheet = false
        pasteboard.clearContents()
        model.openLinkSheet(from: pasteboard)
        check(model.showingLinkSheet && model.linkSheetSeedText == nil,
              "17. «Вставить» при пустом буфере открывает ручной ввод")

        print("----------------------------------------------------------------")
        if failures == 0 {
            print("ВСЕ ПРОВЕРКИ ЭТАПА 10.1 ПРОЙДЕНЫ")
        } else {
            print("ПРОВАЛЕНО: \(failures)")
            exit(1)
        }
    }

    private static func makeTorrentFile() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("verify10a-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = Data("abc".utf8)
        let pieces = Data(InsecureSHA1.digest(data))
        func bstr(_ value: Data) -> Data {
            Data("\(value.count):".utf8) + value
        }
        func bstr(_ value: String) -> Data { bstr(Data(value.utf8)) }
        func bint(_ value: Int64) -> Data { Data("i\(value)e".utf8) }
        func bdict(_ values: [String: Data]) -> Data {
            var output = Data("d".utf8)
            for key in values.keys.sorted() {
                output += bstr(key) + values[key]!
            }
            return output + Data("e".utf8)
        }
        let info = bdict([
            "length": bint(3),
            "name": bstr("One"),
            "piece length": bint(16384),
            "pieces": bstr(pieces)
        ])
        let torrent = bdict(["info": info])
        let url = directory.appendingPathComponent("One.torrent")
        try? torrent.write(to: url)
        return url
    }
}
