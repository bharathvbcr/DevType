import Foundation

/// Clears DevType's own entries from the macOS permission database, so that macOS asks again.
///
/// The case this exists for: a grant saved for an older copy of the app still shows as on in
/// System Settings, while macOS denies the running copy. Requesting again shows no prompt, and
/// only removing the old entry helps. `Scripts/reset-tcc.sh` does the same for developers.
public struct PermissionResetService {
    public struct Outcome: Equatable, Sendable {
        public let succeeded: [PermissionKind]
        public let failed: [PermissionKind]

        public init(succeeded: [PermissionKind], failed: [PermissionKind]) {
            self.succeeded = succeeded
            self.failed = failed
        }

        /// True only when something was reset and nothing failed.
        public var isComplete: Bool { failed.isEmpty && !succeeded.isEmpty }
    }

    /// Runs `executable` with `arguments` and reports whether it exited cleanly.
    public typealias Runner = (_ executable: String, _ arguments: [String]) -> Bool

    public static let tccutilPath = "/usr/bin/tccutil"

    public let bundleID: String
    private let runner: Runner

    /// Fails without a plausible bundle ID: `tccutil reset <service>` with no ID resets that
    /// permission for every app on the Mac.
    public init?(
        bundleID: String?,
        runner: @escaping Runner = PermissionResetService.runTCCUtil
    ) {
        guard let bundleID, Self.isPlausibleBundleID(bundleID) else { return nil }
        self.bundleID = bundleID
        self.runner = runner
    }

    /// The service for the running app, or `nil` for a bare binary, whose permissions belong to
    /// whichever app launched it.
    public static func forRunningApp(bundle: Bundle = .main) -> PermissionResetService? {
        guard ProcessIdentity.isPackagedAppBundle(bundlePath: bundle.bundleURL.path) else { return nil }
        return PermissionResetService(bundleID: bundle.bundleIdentifier)
    }

    /// The service name `tccutil` uses for each permission.
    public static func tccServiceName(for kind: PermissionKind) -> String {
        switch kind {
        case .accessibility: return "Accessibility"
        case .inputMonitoring: return "ListenEvent"
        case .postEvent: return "PostEvent"
        case .microphone: return "Microphone"
        case .speechRecognition: return "SpeechRecognition"
        }
    }

    /// Resets each kind in a fixed order. Blocks for as long as the tool runs, so call it off the
    /// main thread or use `resetAsync`.
    public func reset(_ kinds: Set<PermissionKind>) -> Outcome {
        var succeeded: [PermissionKind] = []
        var failed: [PermissionKind] = []
        for kind in PermissionKind.allCases where kinds.contains(kind) {
            let arguments = ["reset", Self.tccServiceName(for: kind), bundleID]
            let didReset = runner(Self.tccutilPath, arguments)
            if didReset {
                succeeded.append(kind)
            } else {
                failed.append(kind)
            }
            DevTypeLog.permission.notice(
                "[Permission] reset kind=\(DevTypeLog.kindName(kind), privacy: .public) succeeded=\(didReset, privacy: .public)"
            )
        }
        return Outcome(succeeded: succeeded, failed: failed)
    }

    public func resetAsync(
        _ kinds: Set<PermissionKind>,
        workQueue: DispatchQueue = .global(qos: .userInitiated),
        completion: @escaping (Outcome) -> Void
    ) {
        workQueue.async {
            let outcome = self.reset(kinds)
            DispatchQueue.main.async {
                completion(outcome)
            }
        }
    }

    public static func runTCCUtil(executable: String, arguments: [String]) -> Bool {
        guard let result = BoundedProcess.run(
            executable: executable,
            arguments: arguments,
            mergeStandardError: true
        ) else {
            return false
        }
        return result.exitCode == 0 && !result.timedOut
    }

    private static func isPlausibleBundleID(_ value: String) -> Bool {
        guard value.contains("."), value.first?.isLetter == true else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII
                && (CharacterSet.alphanumerics.contains(scalar) || scalar == "." || scalar == "-" || scalar == "_")
        }
    }
}
