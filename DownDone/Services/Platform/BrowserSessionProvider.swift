import Foundation

/// Платформенная абстракция изолированной браузерной сессии.
///
/// macOS: `WKWebView` с `WKWebsiteDataStore.nonPersistent()` внутри
/// `BrowserSessionManager`; обнаружение загрузок через
/// `WKNavigationDelegate`/`WKDownloadDelegate`, а само выполнение
/// идёт через `WebKitDownloadCoordinating`.
/// Windows (будущее): WebView2 с изолированным профилем пользователя.
@MainActor
protocol BrowserSessionPresenting: AnyObject {
    /// Открывает страницу в новой изолированной сессии.
    func open(url: URL, sourcePage: URL?, allowInsecureHTTP: Bool) async
}
