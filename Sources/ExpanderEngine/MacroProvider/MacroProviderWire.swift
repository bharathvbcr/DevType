import Foundation

/// Wire constants and strict JSON-line framing for the optional local macro provider (`devtype-macrod`).
public enum MacroProviderWire {
    /// Wire protocol schema version.
    public static let schemaVersion = 1

    /// Maximum outgoing JSON-line request size in bytes (64 KiB).
    public static let maxRequestBytes = 65_536

    /// Default strict reply byte cap for socket reads (64 KiB).
    public static let defaultReplyCapBytes = 65_536

    /// Hard ceiling for configurable reply byte caps (256 KiB).
    public static let maxReplyCapBytes = 262_144

    /// Truncates `text` to at most `maxBytes` UTF-8 bytes without splitting a Unicode scalar.
    /// Returns `(text, truncated)`.
    public static func truncateUTF8(_ text: String, maxBytes: Int) -> (text: String, truncated: Bool) {
        let limit = max(0, maxBytes)
        let utf8 = text.utf8
        guard utf8.count > limit else { return (text, false) }
        guard limit > 0 else { return ("", true) }

        var byteCount = 0
        var endIndex = text.startIndex
        for scalarIndex in text.unicodeScalars.indices {
            let scalar = text.unicodeScalars[scalarIndex]
            let scalarBytes = scalar.utf8.count
            if byteCount + scalarBytes > limit {
                break
            }
            byteCount += scalarBytes
            endIndex = text.unicodeScalars.index(after: scalarIndex)
        }
        return (String(text[..<endIndex]), true)
    }
}

/// Kind of executable macro delegated to the local macro provider.
public enum MacroProviderKind: String, Codable, Equatable, Sendable {
    case shell
    case script
}

/// One JSON-line execution request sent over the Unix-domain socket.
public struct MacroProviderRequest: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let op: String
    public let kind: MacroProviderKind?
    public let payload: String?
    public let requestID: String

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case op
        case kind
        case payload
        case requestID = "request_id"
    }

    public init(
        kind: MacroProviderKind,
        payload: String,
        requestID: String = UUID().uuidString
    ) {
        self.schemaVersion = MacroProviderWire.schemaVersion
        self.op = "execute"
        self.kind = kind
        self.payload = payload
        self.requestID = requestID
    }

    public static func ping(requestID: String = UUID().uuidString) -> MacroProviderRequest {
        MacroProviderRequest(
            schemaVersion: MacroProviderWire.schemaVersion,
            op: "ping",
            kind: nil,
            payload: nil,
            requestID: requestID
        )
    }

    private init(
        schemaVersion: Int,
        op: String,
        kind: MacroProviderKind?,
        payload: String?,
        requestID: String
    ) {
        self.schemaVersion = schemaVersion
        self.op = op
        self.kind = kind
        self.payload = payload
        self.requestID = requestID
    }

    /// Encodes as a single-line JSON payload (no embedded newlines).
    public func encodeLine() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self),
              data.count <= MacroProviderWire.maxRequestBytes,
              !data.contains(0x0A) else {
            return nil
        }
        return data
    }
}

/// Why a macro provider exchange did not return usable output.
public enum MacroProviderUnavailableReason: String, Sendable, Equatable, CaseIterable {
    case disabled
    case secureInput = "secure_input"
    case secretSnippet = "secret_snippet"
    case invalidSocketPath = "invalid_socket_path"
    case insecureDirectory = "insecure_directory"
    case socketNotFound = "socket_not_found"
    case peerUnauthorized = "peer_unauthorized"
    case connectRefused = "connect_refused"
    case overBound = "over_bound"
    case deadline
    case closedWithoutReply = "closed_without_reply"
    case replyOverCap = "reply_over_cap"
    case replyUnparseable = "reply_unparseable"
}

/// Closed outcome of a single macro provider request.
public enum MacroProviderOutcome: Equatable, Sendable {
    case output(text: String, truncated: Bool)
    case refused(reason: String)
    case error(message: String)
    case unavailable(MacroProviderUnavailableReason)
}

/// Connection health status returned by `MacroProviderClient.probeConnection()`.
public struct MacroProviderProbeStatus: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case disabled
        case connected(allowlistActive: Bool, ruleCount: Int)
        case unavailable(MacroProviderUnavailableReason)
    }

    public let state: State
    public let socketPath: String
    public let latencyMs: Int?

    public init(state: State, socketPath: String, latencyMs: Int? = nil) {
        self.state = state
        self.socketPath = socketPath
        self.latencyMs = latencyMs
    }

    public var isConnected: Bool {
        if case .connected = state { return true }
        return false
    }
}

/// Strict parser for single-line JSON replies from `devtype-macrod`.
public enum MacroProviderReplyParser {
    private static let maxReasonLength = 256

    public static func parseExecution(_ line: Data, maxOutputBytes: Int = MacroProviderWire.defaultReplyCapBytes) -> MacroProviderOutcome {
        guard let object = try? JSONSerialization.jsonObject(with: line, options: []),
              let envelope = object as? [String: Any],
              let status = envelope["status"] as? String,
              integer(envelope["schema_version"]) == MacroProviderWire.schemaVersion else {
            return .unavailable(.replyUnparseable)
        }
        switch status {
        case "ok":
            guard let rawOutput = envelope["output"] as? String else {
                return .unavailable(.replyUnparseable)
            }
            let serverTruncated = bool(envelope["truncated"]) ?? false
            let capped = MacroProviderWire.truncateUTF8(rawOutput, maxBytes: maxOutputBytes)
            return .output(text: capped.text, truncated: serverTruncated || capped.truncated)
        case "refused":
            let reason = boundedString(envelope["reason"]) ?? "refused"
            return .refused(reason: reason)
        case "error":
            let message = boundedString(envelope["message"]) ?? "provider_error"
            return .error(message: message)
        default:
            return .unavailable(.replyUnparseable)
        }
    }

    public static func parsePing(_ line: Data) -> (allowlistActive: Bool, ruleCount: Int)? {
        guard let object = try? JSONSerialization.jsonObject(with: line, options: []),
              let envelope = object as? [String: Any],
              (envelope["status"] as? String) == "ok",
              integer(envelope["schema_version"]) == MacroProviderWire.schemaVersion else {
            return nil
        }
        let allowlistActive = bool(envelope["allowlist_active"]) ?? true
        let ruleCount = max(0, integer(envelope["rule_count"]) ?? 0)
        return (allowlistActive: allowlistActive, ruleCount: ruleCount)
    }

    private static func boundedString(_ raw: Any?) -> String? {
        guard let value = raw as? String, !value.isEmpty else { return nil }
        return String(value.prefix(maxReasonLength))
    }

    private static func bool(_ raw: Any?) -> Bool? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func integer(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue
        guard value.isFinite, value.rounded() == value, abs(value) < 1e15 else { return nil }
        return Int(value)
    }
}
