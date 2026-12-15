import BaselineBenchCore
import Foundation

enum NSUserReplacementError: Error, CustomStringConvertible {
    case isolationNotConfirmed
    case backupFailed(String)
    case restoreFailed(String)

    var description: String {
        switch self {
        case .isolationNotConfirmed:
            return "refusing to mutate NSUserReplacementItems without DEVTYPE_ISOLATED_BENCH_RUNNER=1 (run only on a dedicated isolated macOS runner account)"
        case .backupFailed(let msg):
            return "failed to snapshot NSUserReplacementItems: \(msg)"
        case .restoreFailed(let msg):
            return "failed to restore NSUserReplacementItems: \(msg)"
        }
    }
}

/// Manages safe backup, temporary benchmark entry installation, and guaranteed restore
/// of macOS built-in Text Replacement (`NSUserReplacementItems` in `NSGlobalDomain`).
final class NSUserReplacementManager {
    private var backupData: Data?
    private var hadOriginalValue = false
    private var active = false

    func requireIsolatedRunner() throws -> String {
        let env = ProcessInfo.processInfo.environment
        guard env["DEVTYPE_ISOLATED_BENCH_RUNNER"] == "1" else {
            throw NSUserReplacementError.isolationNotConfirmed
        }
        return env["GITHUB_ACTIONS"] == "true"
            ? "dedicated-self-hosted-gui-account"
            : "isolated-local-bench-account"
    }

    func installTemporaryReplacement(trigger: String, expansion: String) throws {
        let raw = CFPreferencesCopyAppValue(
            TextReplacementStore.defaultsKey as CFString,
            kCFPreferencesAnyApplication
        ) as? [[String: Any]]

        hadOriginalValue = (raw != nil)
        do {
            backupData = try TextReplacementStore.encodeBackup(raw)
        } catch {
            throw NSUserReplacementError.backupFailed(error.localizedDescription)
        }

        let updated = TextReplacementStore.upserting(
            TextReplacementEntry(on: 1, replace: trigger, with: expansion),
            into: raw ?? []
        )
        CFPreferencesSetAppValue(
            TextReplacementStore.defaultsKey as CFString,
            updated as CFPropertyList,
            kCFPreferencesAnyApplication
        )
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        active = true
        // Allow cfprefsd / keyboardservicesd a short settle window to observe the new item.
        Thread.sleep(forTimeInterval: 0.25)
    }

    func restore() throws {
        guard active else { return }
        defer { active = false }

        if hadOriginalValue {
            let restored: [[String: Any]]?
            do {
                restored = try TextReplacementStore.decodeBackup(backupData)
            } catch {
                throw NSUserReplacementError.restoreFailed(error.localizedDescription)
            }
            CFPreferencesSetAppValue(
                TextReplacementStore.defaultsKey as CFString,
                restored as CFPropertyList?,
                kCFPreferencesAnyApplication
            )
        } else {
            CFPreferencesSetAppValue(
                TextReplacementStore.defaultsKey as CFString,
                nil,
                kCFPreferencesAnyApplication
            )
        }
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
    }
}
