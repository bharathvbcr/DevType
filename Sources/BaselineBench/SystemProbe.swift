import AppKit
import ApplicationServices
import BaselineBenchCore
import Carbon
import Darwin
import Foundation
import SafariHarnessCore

enum SystemProbe {
    static func sysctlString(_ name: String) -> String? {
        var size: size_t = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        let decoded = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
        return decoded.isEmpty ? nil : decoded
    }

    static func runProcess(_ path: String, _ arguments: [String]) -> (status: Int32, stdout: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        do {
            try process.run()
            process.waitUntilExit()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            let output = String(bytes: data, encoding: .utf8) ?? ""
            return (process.terminationStatus, output.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return (-1, "")
        }
    }

    static func macOSVersionString() -> String {
        let product = runProcess("/usr/bin/sw_vers", ["-productVersion"]).stdout
        let build = runProcess("/usr/bin/sw_vers", ["-buildVersion"]).stdout
        if !product.isEmpty, !build.isEmpty {
            return "macOS \(product) (\(build))"
        }
        return ProcessInfo.processInfo.operatingSystemVersionString
    }

    static func gitCommitSHA(repoPath: String?) -> String {
        let root = repoPath ?? FileManager.default.currentDirectoryPath
        let result = runProcess("/usr/bin/git", ["-C", root, "rev-parse", "HEAD"])
        if result.status == 0, result.stdout.count == 40 {
            return result.stdout
        }
        if let envSHA = ProcessInfo.processInfo.environment["GITHUB_SHA"], envSHA.count == 40 {
            return envSHA
        }
        return String(repeating: "0", count: 40)
    }

    static func keyboardLayoutID() -> String {
        (CFPreferencesCopyAppValue(
            "AppleCurrentKeyboardLayoutInputSourceID" as CFString,
            "com.apple.HIToolbox" as CFString
        ) as? String) ?? "unknown"
    }

    static func environmentMetadata(isolationLabel: String) -> EnvironmentMetadata {
        EnvironmentMetadata(
            macOSVersion: macOSVersionString(),
            hardwareModel: sysctlString("hw.model") ?? "unknown",
            chip: sysctlString("machdep.cpu.brand_string") ?? "Apple Silicon",
            keyboardLayout: keyboardLayoutID(),
            runnerIsolation: isolationLabel
        )
    }

    static func residentMemoryMB(pid: pid_t) -> Double? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        let bytesRead = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size)
        guard bytesRead == size else { return nil }
        return Double(info.pti_resident_size) / (1_024.0 * 1_024.0)
    }

    static func devTypePID() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: HarnessConstants.devTypeBundleID)
            .first?.processIdentifier
    }

    /// Reads resident memory of macOS's TextInputSwitcher / TextInputMenuAgent or keyboardservicesd
    /// daemon that backs `NSUserReplacementItems`.
    static func baselineDaemonRSSMB() -> Double {
        let candidates = ["keyboardservicesd", "TextInputMenuAgent", "TextInputSwitcher"]
        for name in candidates {
            let result = runProcess("/usr/bin/pgrep", ["-x", name])
            if result.status == 0,
               let firstLine = result.stdout.split(separator: "\n").first,
               let pid = pid_t(firstLine),
               let rss = residentMemoryMB(pid: pid) {
                return BenchmarkStatistics.roundToTenths(rss)
            }
        }
        return 0.0
    }

    static func hasInteractiveWindowServer() -> Bool {
        CGSessionCopyCurrentDictionary() != nil
    }

    static func hasAccessibilityAndPostAccess() -> Bool {
        AXIsProcessTrusted() && CGPreflightPostEventAccess()
    }
}
