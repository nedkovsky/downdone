import Combine
import Foundation
import os

/// Supported UI languages for DownDone (Tier 1 + Tier 2, 17 bundled languages + System).
enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system = "system"
    case en = "en"
    case ru = "ru"
    case zhHans = "zh-Hans"
    case zhHant = "zh-Hant"
    case es = "es"
    case de = "de"
    case fr = "fr"
    case ja = "ja"
    case ko = "ko"
    case ptBR = "pt-BR"
    case it = "it"
    case tr = "tr"
    case pl = "pl"
    case uk = "uk"
    case nl = "nl"
    case id = "id"
    case vi = "vi"

    var id: String { rawValue }

    /// Language codes with bundled translations in `Localizable.xcstrings`.
    static let bundledLanguageCodes: [String] = [
        "en", "ru",
        "zh-Hans", "zh-Hant",
        "es", "de", "fr", "ja", "ko", "pt-BR", "it",
        "tr", "pl", "uk", "nl", "id", "vi"
    ]

    /// Native language name (endonym) shown in the Settings language picker so
    /// users can always recognize their language regardless of the active locale.
    var nativeDisplayName: String {
        switch self {
        case .system: return L10n.t("System (macOS)")
        case .en: return "English"
        case .ru: return "Русский"
        case .zhHans: return "简体中文"
        case .zhHant: return "繁體中文"
        case .es: return "Español"
        case .de: return "Deutsch"
        case .fr: return "Français"
        case .ja: return "日本語"
        case .ko: return "한국어"
        case .ptBR: return "Português (Brasil)"
        case .it: return "Italiano"
        case .tr: return "Türkçe"
        case .pl: return "Polski"
        case .uk: return "Українська"
        case .nl: return "Nederlands"
        case .id: return "Bahasa Indonesia"
        case .vi: return "Tiếng Việt"
        }
    }

    /// Resolves `.system` against the real macOS global language preferences,
    /// ignoring any app-domain `AppleLanguages` override.
    static func resolveSystemLanguageCode() -> String {
        let preferred: [String]
        if let global = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String],
           !global.isEmpty {
            preferred = global
        } else {
            preferred = Locale.preferredLanguages
        }
        return Bundle.preferredLocalizations(
            from: bundledLanguageCodes,
            forPreferences: preferred
        ).first ?? "en"
    }

    var effectiveLanguageCode: String {
        switch self {
        case .system:
            return Self.resolveSystemLanguageCode()
        default:
            return rawValue
        }
    }
}

/// Thread-safe runtime localization engine backed by `Localizable.xcstrings`
/// (compiled by Xcode into `<lang>.lproj/Localizable.strings` + `.stringsdict`).
///
/// Safe to call from any actor, background service, model, formatter, or SwiftUI view.
/// When running standalone CLI verification binaries (`swiftc` without an `.app` bundle),
/// lookups deterministically return the English source/default string.
enum L10n {
    private final class BundleBox: @unchecked Sendable {
        let root: Bundle
        let localized: Bundle
        let hasCompiledTable: Bool

        init(root: Bundle, languageCode: String) {
            self.root = root
            if let lprojBundle = Self.findLprojBundle(in: root, languageCode: languageCode) {
                self.localized = lprojBundle
                self.hasCompiledTable = true
            } else if root.url(forResource: "Localizable", withExtension: "loctable") != nil {
                self.localized = root
                self.hasCompiledTable = true
            } else {
                self.localized = root
                self.hasCompiledTable = false
            }
        }

        private static func findLprojBundle(in root: Bundle, languageCode: String) -> Bundle? {
            let candidates = [
                languageCode,
                languageCode.replacingOccurrences(of: "-", with: "_"),
                languageCode.lowercased()
            ]
            for candidate in candidates {
                if let path = root.path(forResource: candidate, ofType: "lproj"),
                   let bundle = Bundle(path: path) {
                    return bundle
                }
            }
            if languageCode != "en",
               let enPath = root.path(forResource: "en", ofType: "lproj"),
               let enBundle = Bundle(path: enPath) {
                return enBundle
            }
            return nil
        }
    }

    private struct State: Sendable {
        var languageCode: String
        var locale: Locale
        var bundles: BundleBox
    }

    private static let lock = OSAllocatedUnfairLock<State>(
        initialState: makeInitialState()
    )

    private static func makeInitialState() -> State {
        let saved = UserDefaults.standard.string(forKey: LocalizationManager.storageKey)
        let pref = saved.flatMap(AppLanguage.init(rawValue:)) ?? .system
        let desiredCode = pref.effectiveLanguageCode
        let initialBox = BundleBox(root: .main, languageCode: desiredCode)
        let effectiveCode = initialBox.hasCompiledTable ? desiredCode : "en"
        return State(
            languageCode: effectiveCode,
            locale: Locale(identifier: effectiveCode),
            bundles: initialBox
        )
    }

    static var effectiveLanguageCode: String {
        lock.withLock { $0.languageCode }
    }

    static var locale: Locale {
        lock.withLock { $0.locale }
    }

    static func update(languageCode: String) {
        lock.withLock { state in
            let box = BundleBox(root: state.bundles.root, languageCode: languageCode)
            state.languageCode = languageCode
            state.locale = Locale(identifier: languageCode)
            state.bundles = box
        }
    }

    /// Test hook: overrides the root resource bundle (e.g. a compiled test `.app` bundle).
    static func setRootBundle(_ bundle: Bundle, languageCode: String? = nil) {
        lock.withLock { state in
            let code = languageCode ?? state.languageCode
            state.languageCode = code
            state.locale = Locale(identifier: code)
            state.bundles = BundleBox(root: bundle, languageCode: code)
        }
    }

    /// Looks up a static localized string by its English source key (or explicit key + English default).
    static func t(_ key: String, default defaultValue: String? = nil) -> String {
        let state = lock.withLock { $0 }
        let fallback = defaultValue ?? key
        guard state.bundles.hasCompiledTable else {
            return fallback
        }
        return state.bundles.localized.localizedString(
            forKey: key,
            value: fallback,
            table: "Localizable"
        )
    }

    /// Looks up a localized format template and applies `String(format:locale:arguments:)`.
    static func f(_ key: String, default defaultValue: String? = nil, _ args: CVarArg...) -> String {
        let state = lock.withLock { $0 }
        let template = t(key, default: defaultValue)
        return String(format: template, locale: state.locale, arguments: args)
    }

    /// Looks up a pluralized string in `Localizable.xcstrings` (`variations.plural`)
    /// for a key containing `%lld` (e.g. `"%lld items"`).
    static func plural(
        _ key: String,
        count: Int,
        defaultOne: String? = nil,
        defaultOther: String? = nil
    ) -> String {
        let state = lock.withLock { $0 }
        guard state.bundles.hasCompiledTable else {
            let fallbackTemplate: String
            if count == 1, let defaultOne {
                fallbackTemplate = defaultOne
            } else if let defaultOther {
                fallbackTemplate = defaultOther
            } else {
                fallbackTemplate = key
            }
            return String(format: fallbackTemplate, locale: state.locale, count)
        }

        let parts = key.components(separatedBy: "%lld")
        if parts.count == 2 {
            var interpolation = String.LocalizationValue.StringInterpolation(
                literalCapacity: key.count,
                interpolationCount: 1
            )
            interpolation.appendLiteral(parts[0])
            interpolation.appendInterpolation(count)
            interpolation.appendLiteral(parts[1])
            let value = String.LocalizationValue(stringInterpolation: interpolation)
            return String(
                localized: value,
                table: "Localizable",
                bundle: state.bundles.localized,
                locale: state.locale
            )
        }

        return String(format: t(key), locale: state.locale, count)
    }
}

/// Observable controller injected into SwiftUI (`@EnvironmentObject`) to drive
/// instant, restart-free language switching across the entire app.
@MainActor
final class LocalizationManager: ObservableObject {
    static let shared = LocalizationManager()
    nonisolated static let storageKey = "DownDone.appLanguage"

    @Published var language: AppLanguage {
        didSet {
            guard language != oldValue else { return }
            UserDefaults.standard.set(language.rawValue, forKey: Self.storageKey)
            syncAppleLanguagesOverride(for: language)
            applyCurrentLanguage()
        }
    }

    @Published private(set) var effectiveLanguageCode: String
    @Published private(set) var locale: Locale

    private init() {
        let saved = UserDefaults.standard.string(forKey: Self.storageKey)
        let initial = saved.flatMap(AppLanguage.init(rawValue:)) ?? .system
        let code = initial.effectiveLanguageCode
        self.language = initial
        self.effectiveLanguageCode = code
        self.locale = Locale(identifier: code)
        L10n.update(languageCode: code)
    }

    private func applyCurrentLanguage() {
        let code = language.effectiveLanguageCode
        L10n.update(languageCode: code)
        effectiveLanguageCode = code
        locale = Locale(identifier: code)
    }

    /// Mirrors the user's choice into `AppleLanguages` so macOS system chrome
    /// (open/save panels, native Edit/Window menus, Sparkle dialogs) also
    /// matches on the next launch.
    private func syncAppleLanguagesOverride(for language: AppLanguage) {
        switch language {
        case .system:
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        default:
            UserDefaults.standard.set([language.rawValue], forKey: "AppleLanguages")
        }
    }
}
