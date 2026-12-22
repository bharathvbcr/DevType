import Foundation

/// Result of executing one allowlisted command inside `devtype-macrod`.
public enum MacroCommandResult: Equatable, Sendable {
    case success(output: String, truncated: Bool)
    case timedOut
    case failed(message: String)
}

/// Runs an approved command with a strict working directory, per-command timeout,
/// and bounded stdout capture. Lives exclusively in `DevTypeMacrodCore` — never in `DevType.app`.
public enum MacroCommandRunner {
    public static func run(_ plan: ApprovedMacroExecution) -> MacroCommandResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: plan.executable)
        process.arguments = plan.arguments
        process.currentDirectoryURL = URL(fileURLWithPath: plan.workingDirectory, isDirectory: true)
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let lock = NSLock()
        var captured = Data()
        var didTruncate = false
        let captureCap = plan.maxOutputBytes + 1

        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            defer { readGroup.leave() }
            let handle = stdoutPipe.fileHandleForReading
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                lock.lock()
                let remaining = captureCap - captured.count
                if remaining > 0 {
                    captured.append(chunk.prefix(remaining))
                }
                if captured.count > plan.maxOutputBytes {
                    didTruncate = true
                }
                lock.unlock()
            }
        }

        // Drain stderr so the child cannot block on a full stderr pipe.
        DispatchQueue.global(qos: .utility).async {
            let handle = stderrPipe.fileHandleForReading
            while !handle.availableData.isEmpty {}
        }

        let completion = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            completion.signal()
        }

        do {
            try process.run()
        } catch {
            try? stdoutPipe.fileHandleForWriting.close()
            try? stderrPipe.fileHandleForWriting.close()
            return .failed(message: "launch_failed")
        }

        try? stdoutPipe.fileHandleForWriting.close()
        try? stderrPipe.fileHandleForWriting.close()

        let deadline = DispatchTime.now() + .milliseconds(plan.timeoutMs)
        let waitResult = completion.wait(timeout: deadline)
        if waitResult == .timedOut {
            if process.isRunning {
                process.terminate()
                _ = completion.wait(timeout: .now() + .milliseconds(200))
                if process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
            _ = readGroup.wait(timeout: .now() + .milliseconds(200))
            return .timedOut
        }

        _ = readGroup.wait(timeout: .now() + .milliseconds(500))

        guard process.terminationStatus == 0 else {
            return .failed(message: "exit_status_\(process.terminationStatus)")
        }

        lock.lock()
        let rawBytes = captured
        let overflowed = didTruncate
        lock.unlock()

        let cappedBytes = overflowed ? rawBytes.prefix(plan.maxOutputBytes) : rawBytes
        let decoded = decodeUTF8Safe(Data(cappedBytes))
        // Strip a single trailing newline (standard shell command substitution convention).
        let cleaned = decoded.hasSuffix("\n") ? String(decoded.dropLast()) : decoded
        return .success(output: cleaned, truncated: overflowed)
    }

    /// Decodes UTF-8 bytes safely even if truncation landed inside a multi-byte sequence.
    static func decodeUTF8Safe(_ data: Data) -> String {
        if let exact = String(data: data, encoding: .utf8) {
            return exact
        }
        var trimmed = data
        for _ in 0..<4 where !trimmed.isEmpty {
            trimmed.removeLast()
            if let valid = String(data: trimmed, encoding: .utf8) {
                return valid
            }
        }
        // Deliberate lossy fallback: output that is not valid UTF-8 is still shown, with U+FFFD.
        // swiftlint:disable:next optional_data_string_conversion
        return String(decoding: data, as: UTF8.self)
    }
}
