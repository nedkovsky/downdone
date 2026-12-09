import Foundation

/// Идентификатор компонента. Новые инструменты (yt-dlp, ffmpeg, torrent engine)
/// регистрируются через `DependencyManager.register(_:)` без изменения
/// существующей логики менеджера.
struct DependencyComponentID: Hashable, RawRepresentable, Sendable {
    let rawValue: String

    init(rawValue: String) {
        self.rawValue = rawValue
    }

    init(_ rawValue: String) {
        self.rawValue = rawValue
    }

    static let rclone = DependencyComponentID("rclone")
    static let aria2 = DependencyComponentID("aria2")

    /// Зарезервированы для будущих этапов. Сейчас не регистрируются
    /// в каталоге и не создают фиктивных рабочих компонентов.
    static let ytDlp = DependencyComponentID("yt-dlp")
    static let ffmpeg = DependencyComponentID("ffmpeg")
    static let ffprobe = DependencyComponentID("ffprobe")
    static let quickJS = DependencyComponentID("quickjs")
    static let torrentEngine = DependencyComponentID("torrent-engine")
}

/// Откуда получен используемый компонент.
enum DependencyComponentSource: String, Sendable {
    case bundled
    case downloaded
    case verifiedUpdate
    case user
    case system

    var title: String {
        switch self {
        case .downloaded: L10n.t("Downloaded")
        case .bundled: L10n.t("Bundled")
        case .verifiedUpdate: L10n.t("Verified update")
        case .user: L10n.t("Custom")
        case .system: L10n.t("dependency.source.system", default: "System")
        }
    }

    var shortTitle: String {
        switch self {
        case .downloaded: L10n.t("downloaded")
        case .bundled: L10n.t("bundled")
        case .verifiedUpdate: L10n.t("Verified update")
        case .user: L10n.t("custom")
        case .system: L10n.t("system")
        }
    }
}

/// Итог проверки компонента.
enum DependencyValidationState: Equatable, Sendable {
    case ready
    case warning(String)
    case failed(String)

    var title: String {
        switch self {
        case .ready: L10n.t("Ready")
        case .warning: L10n.t("Warning")
        case .failed: L10n.t("Unavailable")
        }
    }
}

/// Описание устанавливаемого компонента: как искать, как проверить,
/// какую версию считать встроенной.
struct DependencyDescriptor: Sendable {
    let id: DependencyComponentID
    /// Отображаемое имя для настроек.
    let displayName: String
    /// Имя исполняемого файла (rclone, aria2c).
    let executableName: String
    /// Версия, зафиксированная во встроенной поставке.
    let pinnedVersion: String
    /// SHA-256 встроенного бинарника из поставки. Обязателен для bundled-компонентов.
    let bundledSHA256: String
    /// Путь внутри .app относительно корня бандла.
    let bundledRelativePath: String
    /// Аргументы для проверки версии. Без shell: всегда массив.
    let versionArguments: [String]
    /// Подстрока, которая обязана быть в выводе версии: защита от запуска
    /// произвольного файла, названного именем компонента.
    let versionOutputNeedle: String
    private let purposeDescriptionProvider: @Sendable () -> String
    /// Что перестаёт работать без этого компонента.
    var purposeDescription: String { purposeDescriptionProvider() }
    /// UserDefaults-ключ с пользовательским путём. Совпадает с историческими
    /// ключами rcloneCustomPath/aria2CustomPath.
    let userPathDefaultsKey: String

    init(
        id: DependencyComponentID,
        displayName: String,
        executableName: String,
        pinnedVersion: String,
        bundledSHA256: String,
        bundledRelativePath: String,
        versionArguments: [String],
        versionOutputNeedle: String,
        purposeDescription: @escaping @Sendable @autoclosure () -> String,
        userPathDefaultsKey: String
    ) {
        self.id = id
        self.displayName = displayName
        self.executableName = executableName
        self.pinnedVersion = pinnedVersion
        self.bundledSHA256 = bundledSHA256
        self.bundledRelativePath = bundledRelativePath
        self.versionArguments = versionArguments
        self.versionOutputNeedle = versionOutputNeedle
        self.purposeDescriptionProvider = purposeDescription
        self.userPathDefaultsKey = userPathDefaultsKey
    }
}

/// Каталог встроенных компонентов DownDone с зафиксированными версиями
/// и хешами поставки (Vendor/bundled-components.json).
enum DependencyCatalog {
    /// Хеш встроенного бинарника для текущей архитектуры. arm64-поставка
    /// описана в Vendor/bundled-components.json, Intel-поставка — в
    /// Vendor/bundled-components-x86_64.json.
    private static func pin(arm64: String, x86_64: String) -> String {
        MachOArchitecture.isIntel ? x86_64 : arm64
    }

    /// rclone v1.76.0, официальная сборка osx-arm64
    /// (downloads.rclone.org, arm64; для Intel-сборок — см. Vendor).
    static var rclone: DependencyDescriptor {
        DependencyDescriptor(
            id: .rclone,
            displayName: "rclone",
            executableName: "rclone",
            pinnedVersion: "1.76.0",
            bundledSHA256: pin(
                arm64: "da7c43d491e41966f4af7f5f4ac34f7dac2c8866e3675393ef0316ebc57ccd42",
                x86_64: "e14d626daf2abfb07b36855ceccb7d6b7899ba4ef209a21aaef00083e3c8e2a0"
            ),
            bundledRelativePath: "Contents/Helpers/rclone",
            versionArguments: ["--version"],
            versionOutputNeedle: "rclone v",
            purposeDescription: L10n.t("Cloud downloads: Yandex Disk and rclone connections."),
            userPathDefaultsKey: "rcloneCustomPath"
        )
    }

    /// aria2 1.37.0, arm64-сборка из поставки Homebrew (собрана из официального
    /// исходного tarball 1.37.0) с релокацией зависимостей в Contents/Frameworks.
    static var aria2: DependencyDescriptor {
        DependencyDescriptor(
            id: .aria2,
            displayName: "aria2",
            executableName: "aria2c",
            pinnedVersion: "1.37.0",
            bundledSHA256: pin(
                arm64: "c378fbcdafec7c78e8d3e4d482accc9d745d6f000b736e71241a9f2dce2b01a8",
                x86_64: "0014d7c62b0c215094f87d99bb8223128a37f83f586d73a34f442c7901e1e97c"
            ),
            bundledRelativePath: "Contents/Helpers/aria2c",
            versionArguments: ["--version"],
            versionOutputNeedle: "aria2 version",
            purposeDescription: L10n.t("Direct HTTP/HTTPS downloads and 8-connection resuming."),
            userPathDefaultsKey: "aria2CustomPath"
        )
    }

    /// yt-dlp 2026.11.23 (official macOS universal PyInstaller build).
    /// Автономен: Python runtime включён в поставку.
    static var ytDlpDescriptor: DependencyDescriptor {
        DependencyDescriptor(
            id: .ytDlp,
            displayName: "yt-dlp",
            executableName: "yt-dlp",
            pinnedVersion: "2026.11.23",
            bundledSHA256: "57654854886d0398a798895aadf5173e2749fbb5e249b9f3728022ab376e11fb",
            bundledRelativePath: "Contents/Helpers/yt-dlp",
            versionArguments: ["--version"],
            versionOutputNeedle: "2026.11.23",
            purposeDescription: L10n.t("Video and audio downloads from supported platforms."),
            userPathDefaultsKey: "ytDlpCustomPath"
        )
    }

    /// FFmpeg 8.0 (static arm64, GPLv3 build). Используется для объединения,
    /// перепаковки и извлечения/конвертации аудио.
    static var ffmpegDescriptor: DependencyDescriptor {
        DependencyDescriptor(
            id: .ffmpeg,
            displayName: "FFmpeg",
            executableName: "ffmpeg",
            pinnedVersion: "8.0",
            bundledSHA256: pin(
                arm64: "ad34337a09dd6b7ab32b30251512795e7229bf1f32c8b0a96fef658d5531e6bf",
                x86_64: "4e94f53803cad262fe628e8228f580b9aa92eec6bf9612273070f76892a6c5a8"
            ),
            bundledRelativePath: "Contents/Helpers/ffmpeg",
            versionArguments: ["-version"],
            versionOutputNeedle: "ffmpeg version",
            purposeDescription: L10n.t("Stream merging and audio conversion for media downloads."),
            userPathDefaultsKey: "ffmpegCustomPath"
        )
    }

    static var ffprobeDescriptor: DependencyDescriptor {
        DependencyDescriptor(
            id: .ffprobe,
            displayName: "FFprobe",
            executableName: "ffprobe",
            pinnedVersion: "8.0",
            bundledSHA256: pin(
                arm64: "d79357b1aa188918b5466fcb5a08376d7343be09163d13987d712300f978027e",
                x86_64: "82c209f0268b7edd20ebd802529ff7258d4f56968e56c1a01e5cec6634619025"
            ),
            bundledRelativePath: "Contents/Helpers/ffprobe",
            versionArguments: ["-version"],
            versionOutputNeedle: "ffprobe version",
            purposeDescription: L10n.t("Verification of finished media files (container and tracks)."),
            userPathDefaultsKey: "ffprobeCustomPath"
        )
    }

    /// QuickJS-NG 0.18.0 (MIT, arm64). Нужен современным YouTube-extractor
    /// для JavaScript challenges (EJS). Node/Deno/Python не требуются.
    static var quickJSDescriptor: DependencyDescriptor {
        DependencyDescriptor(
            id: .quickJS,
            displayName: "QuickJS",
            executableName: "qjs",
            pinnedVersion: "0.18.0",
            bundledSHA256: pin(
                arm64: "91fe89916d3b0a6c01c4dc8382a99c3c1fd91ecfc214aa81ca051902bcce590d",
                x86_64: "fcbcb894a49abd30bf44d2ace2e5827604ccb63fad099df5bc934fa7011e72e5"
            ),
            bundledRelativePath: "Contents/Helpers/qjs",
            versionArguments: ["--help"],
            versionOutputNeedle: "QuickJS",
            purposeDescription: L10n.t("JavaScript engine for yt-dlp YouTube challenges."),
            userPathDefaultsKey: "quickJSCustomPath"
        )
    }

    static var bundled: [DependencyDescriptor] {
        [
            rclone,
            aria2,
            ytDlpDescriptor,
            ffmpegDescriptor,
            ffprobeDescriptor,
            quickJSDescriptor
        ]
    }
}
