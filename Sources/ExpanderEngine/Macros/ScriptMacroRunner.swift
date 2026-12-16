import Darwin
import Foundation

/// Failure reasons for shell and script macro execution.
/// No partial stdout is ever returned on failure.
public enum ScriptExecutionFailure: Error, Equatable, Sendable {
    case disabledGlobally
    case blockedInSecretSnippet
    case blockedBySecureInput
    case unapproved
    case emptyCommand
    case spawnFailed(Int32)
    case timedOut(TimeInterval)
    case nonZeroExit(Int32)
    case outputTooLarge(limit: Int)
    case inputTooLarge(limit: Int)
    case invalidUTF8

    public var localizationKey: String {
        switch self {
        case .disabledGlobally: return "script.error.disabled"
        case .blockedInSecretSnippet: return "script.error.secretBlocked"
        case .blockedBySecureInput: return "script.error.secureInput"
        case .unapproved: return "script.error.unapproved"
        case .emptyCommand: return "script.error.empty"
        case .spawnFailed: return "script.error.spawnFailed"
        case .timedOut: return "script.error.timedOut"
        case .nonZeroExit: return "script.error.nonZeroExit"
        case .outputTooLarge: return "script.error.outputTooLarge"
        case .inputTooLarge: return "script.error.inputTooLarge"
        case .invalidUTF8: return "script.error.invalidUTF8"
        }
    }
}

/// Runs approved shell and script commands asynchronously on a dedicated background worker queue
/// with a scrubbed environment, process-group timeout termination, and a hard stdout byte cap
/// matching `MacroDocument.maximumUTF16`.
public enum ScriptMacroRunner {
    public static let defaultOutputByteCap = MacroDocument.maximumUTF16
    /// Maximum aggregate UTF-8 byte size across all `DEVTYPE_FILL_*` environment entries.
    public static let maximumFillEnvironmentBytes = 64 * 1_024
    /// Maximum UTF-8 byte size for the JSON payload delivered on child stdin.
    public static let maximumFillStdinBytes = 256 * 1_024
    private static let terminationGrace: TimeInterval = 0.25

    private static let workerQueue = DispatchQueue(
        label: "com.devtype.scriptMacroWorker",
        qos: .userInitiated,
        attributes: .concurrent
    )

    /// Explicit allowlist of safe POSIX/macOS environment variables passed to child processes.
    /// Everything else (API keys, tokens, passwords, cloud credentials, DevType secrets) is scrubbed.
    private static let allowedEnvironmentKeys: Set<String> = [
        "PATH",
        "HOME",
        "USER",
        "LOGNAME",
        "SHELL",
        "LANG",
        "LC_ALL",
        "LC_CTYPE",
        "TERM",
        "TMPDIR",
        "XDG_CONFIG_HOME",
        "XDG_CACHE_HOME",
        "XDG_DATA_HOME"
    ]

    /// Returns a minimal, scrubbed child environment containing only safe POSIX basics.
    public static func scrubbedEnvironment(
        from source: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var clean: [String: String] = [:]
        for key in allowedEnvironmentKeys {
            if let value = source[key], !value.isEmpty {
                clean[key] = value
            }
        }
        clean["PATH"] = pathWithDefaultSegments(clean["PATH"])
        return clean
    }

    /// Directories every child PATH carries. An app launched from the Dock inherits launchd's
    /// minimal PATH, which lacks Homebrew and /usr/local, so a command that works in the user's
    /// terminal would fail only when DevType runs it.
    public static let defaultPathSegments = [
        "/usr/local/bin", "/opt/homebrew/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"
    ]

    /// The inherited PATH, in its own order, followed by each default segment it lacks.
    static func pathWithDefaultSegments(_ inherited: String?) -> String {
        var segments: [String] = []
        for segment in (inherited ?? "").split(separator: ":").map(String.init)
            where !segment.isEmpty && !segments.contains(segment) {
            segments.append(segment)
        }
        for segment in defaultPathSegments where !segments.contains(segment) {
            segments.append(segment)
        }
        return segments.joined(separator: ":")
    }

    /// Resolves the executable and arguments for a `ScriptCommandDescriptor`.
    public static func invocation(for descriptor: ScriptCommandDescriptor) -> (executable: String, arguments: [String])? {
        let trimmed = descriptor.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        switch descriptor.kind {
        case .shell:
            return ("/bin/sh", ["-c", descriptor.command])
        case .script:
            let lower = trimmed.lowercased()
            if lower.hasPrefix("applescript:") {
                let body = String(trimmed.dropFirst("applescript:".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !body.isEmpty else { return nil }
                return ("/usr/bin/osascript", ["-e", body])
            }
            if lower.hasPrefix("osascript:") {
                let body = String(trimmed.dropFirst("osascript:".count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !body.isEmpty else { return nil }
                return ("/usr/bin/osascript", ["-e", body])
            }
            return ("/bin/sh", ["-c", descriptor.command])
        }
    }

    /// Normalizes a fill-in field name into a POSIX-safe `DEVTYPE_FILL_<NAME>` environment key.
    /// Returns `nil` when `fieldName` has no ASCII alphanumeric characters or collides with
    /// the reserved `DEVTYPE_FILL_JSON` key.
    public static func fillEnvironmentKey(for fieldName: String) -> String? {
        var suffix = ""
        var lastWasUnderscore = false
        for scalar in fieldName.unicodeScalars {
            if (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
                || (scalar.value >= 0x30 && scalar.value <= 0x39) {
                suffix.append(Character(scalar).uppercased())
                lastWasUnderscore = false
            } else if !suffix.isEmpty, !lastWasUnderscore {
                suffix.append("_")
                lastWasUnderscore = true
            }
        }
        while suffix.hasSuffix("_") {
            suffix.removeLast()
        }
        guard !suffix.isEmpty, suffix != "JSON" else { return nil }
        return "DEVTYPE_FILL_\(suffix)"
    }

    /// Builds the bounded `DEVTYPE_FILL_*` environment additions and JSON stdin payload
    /// from active visible fill-in inputs. Values are never interpolated into command strings.
    public static func buildFillPayload(
        from fillInputs: [String: String],
        maxEnvBytes: Int = maximumFillEnvironmentBytes,
        maxStdinBytes: Int = maximumFillStdinBytes
    ) -> Result<(environment: [String: String], stdinData: Data), ScriptExecutionFailure> {
        guard !fillInputs.isEmpty else {
            return .success((environment: [:], stdinData: Data()))
        }
        let clampedStdinLimit = max(0, maxStdinBytes)
        let clampedEnvLimit = max(0, maxEnvBytes)

        let stdinData: Data
        do {
            stdinData = try JSONSerialization.data(
                withJSONObject: fillInputs,
                options: [.sortedKeys]
            )
        } catch {
            return .failure(.inputTooLarge(limit: clampedStdinLimit))
        }
        guard stdinData.count <= clampedStdinLimit else {
            return .failure(.inputTooLarge(limit: clampedStdinLimit))
        }

        var envAdditions: [String: String] = [:]
        for name in fillInputs.keys.sorted() {
            guard let value = fillInputs[name],
                  let key = fillEnvironmentKey(for: name) else { continue }
            // Strip NUL bytes for POSIX C-string safety in `envp`.
            let safeValue = value.replacingOccurrences(of: "\0", with: "")
            envAdditions[key] = safeValue
        }
        if let jsonString = String(bytes: stdinData, encoding: .utf8) {
            envAdditions["DEVTYPE_FILL_JSON"] = jsonString
        }

        var totalEnvBytes = 0
        for (key, value) in envAdditions {
            totalEnvBytes += key.utf8.count + 1 + value.utf8.count + 1
            if totalEnvBytes > clampedEnvLimit {
                return .failure(.inputTooLarge(limit: clampedEnvLimit))
            }
        }
        return .success((environment: envAdditions, stdinData: stdinData))
    }

    /// Runs a single command asynchronously on the background worker queue.
    public static func runAsync(
        _ descriptor: ScriptCommandDescriptor,
        timeout: TimeInterval = ScriptMacroPreferences.timeout(),
        outputLimit: Int = defaultOutputByteCap,
        environment: [String: String]? = nil,
        fillInputs: [String: String] = [:],
        completion: @escaping @Sendable (Result<String, ScriptExecutionFailure>) -> Void
    ) {
        workerQueue.async {
            let result = runSync(
                descriptor,
                timeout: timeout,
                outputLimit: outputLimit,
                environment: environment,
                fillInputs: fillInputs
            )
            completion(result)
        }
    }

    /// Runs all commands in `commands` sequentially on the background worker queue, stopping on
    /// the first failure so no partial output is ever delivered.
    public static func resolveAllAsync(
        commands: [ScriptCommandDescriptor],
        timeout: TimeInterval = ScriptMacroPreferences.timeout(),
        outputLimit: Int = defaultOutputByteCap,
        environment: [String: String]? = nil,
        fillInputs: [String: String] = [:],
        completion: @escaping @Sendable (Result<[ScriptCommandDescriptor: String], ScriptExecutionFailure>) -> Void
    ) {
        workerQueue.async {
            var resolved: [ScriptCommandDescriptor: String] = [:]
            for descriptor in commands {
                if resolved[descriptor] != nil { continue }
                switch runSync(
                    descriptor,
                    timeout: timeout,
                    outputLimit: outputLimit,
                    environment: environment,
                    fillInputs: fillInputs
                ) {
                case .success(let output):
                    resolved[descriptor] = output
                case .failure(let error):
                    completion(.failure(error))
                    return
                }
            }
            completion(.success(resolved))
        }
    }

    /// Executes `descriptor` in its own process group (`POSIX_SPAWN_SETPGROUP`) so timeout or
    /// output-cap violations cleanly terminate the entire process group via `kill(-pid, ...)`.
    /// Must only be called off the main thread.
    public static func runSync(
        _ descriptor: ScriptCommandDescriptor,
        timeout: TimeInterval = ScriptMacroPreferences.defaultTimeout,
        outputLimit: Int = defaultOutputByteCap,
        environment: [String: String]? = nil,
        fillInputs: [String: String] = [:]
    ) -> Result<String, ScriptExecutionFailure> {
        guard let (executable, arguments) = invocation(for: descriptor) else {
            return .failure(.emptyCommand)
        }
        let fillPayload: (environment: [String: String], stdinData: Data)
        switch buildFillPayload(from: fillInputs) {
        case .success(let payload):
            fillPayload = payload
        case .failure(let error):
            return .failure(error)
        }
        let clampedTimeout = ScriptMacroPreferences.clampTimeout(timeout)
        let clampedOutputLimit = min(max(outputLimit, 0), MacroDocument.maximumUTF16)

        var pipeFDs: [Int32] = [0, 0]
        guard pipe(&pipeFDs) == 0 else {
            return .failure(.spawnFailed(errno))
        }
        let readFD = pipeFDs[0]
        let writeFD = pipeFDs[1]
        var readClosed = false
        var writeClosed = false

        var stdinReadFD: Int32 = -1
        var stdinWriteFD: Int32 = -1
        var stdinReadClosed = true
        var stdinWriteClosed = true

        defer {
            if !readClosed { close(readFD) }
            if !writeClosed { close(writeFD) }
            if !stdinReadClosed { close(stdinReadFD) }
            if !stdinWriteClosed { close(stdinWriteFD) }
        }

        let hasStdinPayload = !fillPayload.stdinData.isEmpty
        if hasStdinPayload {
            var stdinPipeFDs: [Int32] = [0, 0]
            guard pipe(&stdinPipeFDs) == 0 else {
                return .failure(.spawnFailed(errno))
            }
            stdinReadFD = stdinPipeFDs[0]
            stdinWriteFD = stdinPipeFDs[1]
            stdinReadClosed = false
            stdinWriteClosed = false

            let stdinFlags = fcntl(stdinWriteFD, F_GETFL)
            guard stdinFlags != -1, fcntl(stdinWriteFD, F_SETFL, stdinFlags | O_NONBLOCK) != -1 else {
                return .failure(.spawnFailed(errno))
            }
            _ = fcntl(stdinReadFD, F_SETFD, FD_CLOEXEC)
            _ = fcntl(stdinWriteFD, F_SETFD, FD_CLOEXEC)
            _ = fcntl(stdinWriteFD, F_SETNOSIGPIPE, 1)
        }

        let flags = fcntl(readFD, F_GETFL)
        guard flags != -1, fcntl(readFD, F_SETFL, flags | O_NONBLOCK) != -1 else {
            return .failure(.spawnFailed(errno))
        }
        _ = fcntl(readFD, F_SETFD, FD_CLOEXEC)

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        if hasStdinPayload {
            posix_spawn_file_actions_adddup2(&fileActions, stdinReadFD, STDIN_FILENO)
            posix_spawn_file_actions_addclose(&fileActions, stdinReadFD)
            posix_spawn_file_actions_addclose(&fileActions, stdinWriteFD)
        } else {
            posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        }
        posix_spawn_file_actions_adddup2(&fileActions, writeFD, STDOUT_FILENO)
        posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addclose(&fileActions, readFD)
        posix_spawn_file_actions_addclose(&fileActions, writeFD)

        var spawnAttr: posix_spawnattr_t?
        posix_spawnattr_init(&spawnAttr)
        defer { posix_spawnattr_destroy(&spawnAttr) }
        // Place the child in its own process group (pgid == child pid) so timeout/limit kills
        // terminate both the shell and every background descendant.
        posix_spawnattr_setpgroup(&spawnAttr, 0)
        posix_spawnattr_setflags(&spawnAttr, Int16(POSIX_SPAWN_SETPGROUP))

        let argvStrings = [executable] + arguments
        var envDict = scrubbedEnvironment(from: environment ?? ProcessInfo.processInfo.environment)
        // Add validated active fill-in variables only AFTER `scrubbedEnvironment` has stripped
        // inherited secrets and untrusted process environment variables.
        for (key, value) in fillPayload.environment {
            envDict[key] = value
        }
        let envStrings = envDict.map { "\($0.key)=\($0.value)" }

        var argvC: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) } + [nil]
        var envpC: [UnsafeMutablePointer<CChar>?] = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in argvC { if let ptr { free(ptr) } }
            for ptr in envpC { if let ptr { free(ptr) } }
        }

        var pid: pid_t = 0
        let spawnStatus = posix_spawn(&pid, executable, &fileActions, &spawnAttr, &argvC, &envpC)
        close(writeFD)
        writeClosed = true
        if !stdinReadClosed {
            close(stdinReadFD)
            stdinReadClosed = true
        }

        guard spawnStatus == 0, pid > 0 else {
            return .failure(.spawnFailed(spawnStatus))
        }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16_384)
        var stdinOffset = 0
        let stdinBytes = [UInt8](fillPayload.stdinData)
        var reachedEOF = false
        var readFailed = false
        var exceededLimit = false
        var timedOut = false
        var exited = false
        var waitStatus: Int32 = 0

        let deadline = ProcessInfo.processInfo.systemUptime + clampedTimeout

        func terminateProcessGroup() {
            // Negative pid targets the entire process group created via POSIX_SPAWN_SETPGROUP.
            _ = kill(-pid, SIGTERM)
            let graceDeadline = ProcessInfo.processInfo.systemUptime + terminationGrace
            while ProcessInfo.processInfo.systemUptime < graceDeadline {
                let reaped = waitpid(pid, &waitStatus, WNOHANG)
                if reaped == pid || (reaped == -1 && errno == ECHILD) {
                    exited = true
                    break
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
            if !exited {
                _ = kill(-pid, SIGKILL)
                let killDeadline = ProcessInfo.processInfo.systemUptime + terminationGrace
                while ProcessInfo.processInfo.systemUptime < killDeadline {
                    let reaped = waitpid(pid, &waitStatus, WNOHANG)
                    if reaped == pid || (reaped == -1 && errno == ECHILD) {
                        exited = true
                        break
                    }
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }
            // Ensure no lingering group members remain.
            _ = kill(-pid, SIGKILL)
        }

        while true {
            if !stdinWriteClosed {
                while stdinOffset < stdinBytes.count {
                    let remaining = stdinBytes.count - stdinOffset
                    let written = stdinBytes.withUnsafeBytes { rawBuffer -> Int in
                        guard let base = rawBuffer.baseAddress else { return 0 }
                        return Darwin.write(stdinWriteFD, base.advanced(by: stdinOffset), remaining)
                    }
                    if written > 0 {
                        stdinOffset += written
                    } else if written < 0 {
                        if errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR {
                            break
                        }
                        close(stdinWriteFD)
                        stdinWriteClosed = true
                        break
                    } else {
                        break
                    }
                }
                if !stdinWriteClosed && stdinOffset >= stdinBytes.count {
                    close(stdinWriteFD)
                    stdinWriteClosed = true
                }
            }

            if !reachedEOF && !readFailed {
                for _ in 0..<16 {
                    let count = buffer.withUnsafeMutableBytes {
                        Darwin.read(readFD, $0.baseAddress, $0.count)
                    }
                    if count > 0 {
                        if data.count + count > clampedOutputLimit {
                            exceededLimit = true
                            break
                        }
                        data.append(contentsOf: buffer.prefix(count))
                    } else if count == 0 {
                        reachedEOF = true
                        break
                    } else {
                        if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                            readFailed = true
                        }
                        break
                    }
                }
            }

            if exceededLimit {
                terminateProcessGroup()
                return .failure(.outputTooLarge(limit: clampedOutputLimit))
            }

            if !exited {
                let reaped = waitpid(pid, &waitStatus, WNOHANG)
                if reaped == pid {
                    exited = true
                } else if reaped == -1 && errno == ECHILD {
                    exited = true
                }
            }

            if exited && (reachedEOF || readFailed) {
                break
            }

            if ProcessInfo.processInfo.systemUptime >= deadline {
                timedOut = true
                terminateProcessGroup()
                return .failure(.timedOut(clampedTimeout))
            }

            Thread.sleep(forTimeInterval: 0.005)
        }

        guard !timedOut else {
            return .failure(.timedOut(clampedTimeout))
        }

        let exitCode: Int32
        if (waitStatus & 0x7F) == 0 {
            exitCode = (waitStatus >> 8) & 0xFF
        } else {
            exitCode = -(waitStatus & 0x7F)
        }
        guard exitCode == 0 else {
            return .failure(.nonZeroExit(exitCode))
        }

        guard var output = String(data: data, encoding: .utf8) else {
            return .failure(.invalidUTF8)
        }
        // Trim trailing newlines like shell command substitution `$(...)`.
        while output.hasSuffix("\n") || output.hasSuffix("\r") {
            output.removeLast()
        }
        if output.utf16.count > clampedOutputLimit {
            return .failure(.outputTooLarge(limit: clampedOutputLimit))
        }
        return .success(output)
    }
}
