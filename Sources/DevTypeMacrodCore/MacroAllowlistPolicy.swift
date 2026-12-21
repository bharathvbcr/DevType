import Foundation

/// Evaluated execution plan approved by `MacroAllowlistPolicy`.
public struct ApprovedMacroExecution: Equatable, Sendable {
    public let ruleID: String
    public let executable: String
    public let arguments: [String]
    public let workingDirectory: String
    public let timeoutMs: Int
    public let maxOutputBytes: Int

    public init(
        ruleID: String,
        executable: String,
        arguments: [String],
        workingDirectory: String,
        timeoutMs: Int,
        maxOutputBytes: Int
    ) {
        self.ruleID = ruleID
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.timeoutMs = timeoutMs
        self.maxOutputBytes = maxOutputBytes
    }
}

/// Reason `MacroAllowlistPolicy` refused a request.
public enum MacroPolicyRefusal: String, Error, Equatable, Sendable {
    case emptyPayload = "empty_payload"
    case notAllowlisted = "not_allowlisted"
    case workingDirectoryDenied = "working_directory_denied"
    case invalidExecutable = "invalid_executable"
}

/// Default-deny allowlist and working-directory policy evaluator for `devtype-macrod`.
public enum MacroAllowlistPolicy {
    public static func evaluate(
        kind: DaemonMacroKind,
        payload: String,
        config: MacroDaemonConfig
    ) -> Result<ApprovedMacroExecution, MacroPolicyRefusal> {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .failure(.emptyPayload)
        }

        guard let rule = config.allowlist.first(where: { matches(rule: $0, kind: kind, payload: trimmed) }) else {
            return .failure(.notAllowlisted)
        }

        let rawWorkingDir = rule.workingDirectory
            ?? config.defaultWorkingDirectory
            ?? FileManager.default.currentDirectoryPath
        guard let resolvedWorkingDir = resolveAllowedWorkingDirectory(
            rawWorkingDir,
            allowedDirectories: config.allowedWorkingDirectories
        ) else {
            return .failure(.workingDirectoryDenied)
        }

        let executable: String
        let arguments: [String]
        if let configuredExec = rule.executable, !configuredExec.isEmpty {
            guard configuredExec.hasPrefix("/") else {
                return .failure(.invalidExecutable)
            }
            executable = configuredExec
            arguments = rule.arguments ?? []
        } else {
            switch kind {
            case .shell:
                executable = "/bin/sh"
                arguments = ["-c", trimmed]
            case .script:
                if trimmed.hasPrefix("applescript:") {
                    let body = String(trimmed.dropFirst("applescript:".count))
                    executable = "/usr/bin/osascript"
                    arguments = ["-e", body]
                } else {
                    executable = "/bin/sh"
                    arguments = ["-c", trimmed]
                }
            }
        }

        let timeoutMs = min(
            max(rule.timeoutMs ?? config.defaultTimeoutMs, MacroDaemonConfig.minTimeoutMs),
            MacroDaemonConfig.maxTimeoutMs
        )
        let maxOutputBytes = min(
            max(rule.maxOutputBytes ?? config.maxOutputBytes, MacroDaemonConfig.minOutputBytes),
            MacroDaemonConfig.maxOutputBytesLimit
        )

        return .success(ApprovedMacroExecution(
            ruleID: rule.id,
            executable: executable,
            arguments: arguments,
            workingDirectory: resolvedWorkingDir,
            timeoutMs: timeoutMs,
            maxOutputBytes: maxOutputBytes
        ))
    }

    static func matches(rule: MacroAllowlistRule, kind: DaemonMacroKind, payload: String) -> Bool {
        guard rule.kind == kind else { return false }
        if let exact = rule.exactCommand, !exact.isEmpty {
            return payload == exact
        }
        if let prefix = rule.commandPrefix, !prefix.isEmpty {
            guard payload.hasPrefix(prefix) else { return false }
            if payload.count == prefix.count { return true }
            let boundaryIndex = payload.index(payload.startIndex, offsetBy: prefix.count)
            return payload[boundaryIndex] == " " || payload[boundaryIndex] == "\t"
        }
        return false
    }

    static func resolveAllowedWorkingDirectory(
        _ candidate: String,
        allowedDirectories: [String]
    ) -> String? {
        guard !allowedDirectories.isEmpty else { return nil }
        let expandedCandidate = (candidate as NSString).expandingTildeInPath
        let canonicalCandidate = URL(fileURLWithPath: expandedCandidate)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: canonicalCandidate, isDirectory: &isDir),
              isDir.boolValue else {
            return nil
        }

        for allowed in allowedDirectories {
            let expandedAllowed = (allowed as NSString).expandingTildeInPath
            let canonicalAllowed = URL(fileURLWithPath: expandedAllowed)
                .standardizedFileURL
                .resolvingSymlinksInPath()
                .path
            if canonicalCandidate == canonicalAllowed {
                return canonicalCandidate
            }
            let prefix = canonicalAllowed.hasSuffix("/") ? canonicalAllowed : canonicalAllowed + "/"
            if canonicalCandidate.hasPrefix(prefix) {
                return canonicalCandidate
            }
        }
        return nil
    }
}
