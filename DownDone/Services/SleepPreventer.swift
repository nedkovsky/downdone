import Foundation
import IOKit.pwr_mgt

extension SleepPreventer: SleepProtecting {}

/// Держит IOPM assertion, пока есть активные загрузки.
/// Создание идемпотентно: повторный acquire не создаёт дубликат.
@MainActor
final class SleepPreventer {
    private var assertionID: IOPMAssertionID = 0

    var isActive: Bool { assertionID != 0 }

    func acquire() {
        guard assertionID == 0 else { return }

        var newAssertion: IOPMAssertionID = 0
        let reason = L10n.t("DownDone: active download") as CFString
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &newAssertion
        )

        if result == kIOReturnSuccess {
            assertionID = newAssertion
        }
    }

    func release() {
        guard assertionID != 0 else { return }
        IOPMAssertionRelease(assertionID)
        assertionID = 0
    }
}

enum SystemPowerControl {
    @discardableResult
    static func sleepSystem() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["sleepnow"]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return false
        }
        let deadline = Date().addingTimeInterval(2.0)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            return true
        }
        return process.terminationStatus == 0
    }
}
