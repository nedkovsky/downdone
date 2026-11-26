import Foundation

/// Платформенная абстракция удержания системы от сна на время загрузок.
///
/// macOS: `IOPMAssertion` (`kIOPMAssertionTypePreventUserIdleSystemSleep`).
/// Windows (будущее): Power Request (`PowerSetRequest`/`SetThreadExecutionState`).
@MainActor
protocol SleepProtecting: AnyObject {
    func acquire()
    func release()
    var isActive: Bool { get }
}
