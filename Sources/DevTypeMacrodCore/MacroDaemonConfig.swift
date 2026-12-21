import Foundation

/// Kind of macro handled by `devtype-macrod`.
public enum DaemonMacroKind: String, Codable, Equatable, Sendable {
    case shell
    case script
}

/// One user-edited allowlist rule permitting a specific command or command prefix.
public struct MacroAllowlistRule: Codable, Equatable, Sendable {
    public let id: String
    public let kind: DaemonMacroKind
    /// Exact payload match (highest specificity).
    public let exactCommand: String?
    /// Prefix match for parameterized commands (must match on a token boundary or exact string).
    public let commandPrefix: String?
    /// Optional explicit executable path (e.g. `/usr/bin/git` or `/bin/sh`).
    public let executable: String?
    /// Optional explicit arguments when using `executable` directly (no shell interpolation).
    public let arguments: [String]?
    /// Optional working directory for this rule (must satisfy `allowedWorkingDirectories`).
    public let workingDirectory: String?
    /// Optional per-rule timeout in milliseconds (clamped to 50...10000 ms).
    public let timeoutMs: Int?
    /// Optional per-rule output byte cap (clamped to 64...65536 bytes).
    public let maxOutputBytes: Int?

    public init(
        id: String,
        kind: DaemonMacroKind,
        exactCommand: String? = nil,
        commandPrefix: String? = nil,
        executable: String? = nil,
        arguments: [String]? = nil,
        workingDirectory: String? = nil,
        timeoutMs: Int? = nil,
        maxOutputBytes: Int? = nil
    ) {
        self.id = id
        self.kind = kind
        self.exactCommand = exactCommand
        self.commandPrefix = commandPrefix
        self.executable = executable
        self.arguments = arguments
        self.workingDirectory = workingDirectory
        self.timeoutMs = timeoutMs
        self.maxOutputBytes = maxOutputBytes
    }
}

/// User-edited configuration for `devtype-macrod`.
///
/// Default-deny: an empty `allowlist` refuses every macro request.
public struct MacroDaemonConfig: Codable, Equatable, Sendable {
    public static let defaultSocketRelativeToHome = "Library/Caches/devtype/macro.sock"
    public static let defaultConfigRelativeToHome = ".config/devtype/macrod.json"
    public static let minTimeoutMs = 50
    public static let maxTimeoutMs = 10_000
    public static let defaultTimeoutMs = 2_000
    public static let minOutputBytes = 64
    public static let maxOutputBytesLimit = 65_536
    public static let defaultMaxOutputBytes = 16_384

    public let socketPath: String?
    public let allowlist: [MacroAllowlistRule]
    public let allowedWorkingDirectories: [String]
    public let defaultWorkingDirectory: String?
    public let defaultTimeoutMs: Int
    public let maxOutputBytes: Int

    public init(
        socketPath: String? = nil,
        allowlist: [MacroAllowlistRule] = [],
        allowedWorkingDirectories: [String] = [],
        defaultWorkingDirectory: String? = nil,
        defaultTimeoutMs: Int = MacroDaemonConfig.defaultTimeoutMs,
        maxOutputBytes: Int = MacroDaemonConfig.defaultMaxOutputBytes
    ) {
        self.socketPath = socketPath
        self.allowlist = allowlist
        self.allowedWorkingDirectories = allowedWorkingDirectories
        self.defaultWorkingDirectory = defaultWorkingDirectory
        self.defaultTimeoutMs = min(max(defaultTimeoutMs, Self.minTimeoutMs), Self.maxTimeoutMs)
        self.maxOutputBytes = min(max(maxOutputBytes, Self.minOutputBytes), Self.maxOutputBytesLimit)
    }

    public static func defaultSocketPath(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let override = environment["DEVTYPE_MACRO_SOCKET"], !override.isEmpty {
            return override
        }
        guard let home = environment["HOME"], !home.isEmpty else { return nil }
        return (home as NSString).appendingPathComponent(defaultSocketRelativeToHome)
    }

    public static func defaultConfigPath(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        guard let home = environment["HOME"], !home.isEmpty else { return nil }
        return (home as NSString).appendingPathComponent(defaultConfigRelativeToHome)
    }

    public static func load(from url: URL) throws -> MacroDaemonConfig {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(MacroDaemonConfig.self, from: data)
    }

    public static func sampleJSON() -> String {
        let sample = MacroDaemonConfig(
            socketPath: nil,
            allowlist: [
                MacroAllowlistRule(
                    id: "git-branch",
                    kind: .shell,
                    exactCommand: "git rev-parse --abbrev-ref HEAD",
                    executable: "/usr/bin/git",
                    arguments: ["rev-parse", "--abbrev-ref", "HEAD"],
                    workingDirectory: nil,
                    timeoutMs: 1_000,
                    maxOutputBytes: 4_096
                )
            ],
            allowedWorkingDirectories: ["/tmp"],
            defaultWorkingDirectory: "/tmp",
            defaultTimeoutMs: defaultTimeoutMs,
            maxOutputBytes: defaultMaxOutputBytes
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(sample), let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }
}
