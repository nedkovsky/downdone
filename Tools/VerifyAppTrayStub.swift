import Foundation

/// Минимальная заглушка AppTrayController для автономных проверок AppModel.
/// Настоящий контроллер зависит от AppKit-меню и SwiftUI-представлений
/// (TrayPhoneShareView) и в проверки не входит.
@MainActor
final class AppTrayController {
    static weak var shared: AppTrayController?
    var closeBehavior: CloseBehavior = .ask
}
