import CryptoKit
import Foundation

/// Content-free identifiers and shape metadata for user-controlled text in diagnostics.
///
/// The salt exists only for this process. That keeps repeated values correlatable inside one
/// report while preventing a copied report from becoming an offline dictionary of short triggers.
enum DiagnosticPrivacy {
    private static let salt: Data = {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }()

    static func fingerprint(_ value: String, domain: String) -> String {
        var hasher = SHA256()
        hasher.update(data: salt)
        hasher.update(data: Data(domain.utf8))
        hasher.update(data: Data([0]))
        // Avoid materializing an attacker-sized trigger/path as one second `Data` allocation.
        // The source string already exists in its owner; diagnostics hash it through a fixed-size
        // scratch buffer so report construction adds bounded memory.
        var chunk: [UInt8] = []
        chunk.reserveCapacity(4_096)
        for byte in value.utf8 {
            chunk.append(byte)
            if chunk.count == 4_096 {
                hasher.update(data: Data(chunk))
                chunk.removeAll(keepingCapacity: true)
            }
        }
        if !chunk.isEmpty {
            hasher.update(data: Data(chunk))
        }
        return hasher.finalize().prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// Bundle IDs and other diagnostic identifiers are useful verbatim at normal sizes. A value
    /// over the byte cap, or one that contains a Unicode control scalar (C0, DEL, or C1), is
    /// represented only by bounded shape metadata so one field cannot dominate the report or
    /// echo a newline-split payload. Space, letters, combining marks, and format scalars stay
    /// verbatim while they are under the cap.
    static func boundedIdentifier(
        _ value: String,
        label: String,
        domain: String,
        maxUTF8Bytes: Int = 512
    ) -> String {
        let cap = max(0, maxUTF8Bytes)
        if value.utf8.count > cap || value.unicodeScalars.contains(where: {
            $0.properties.generalCategory == .control
        }) {
            return textShape(value, label: label, domain: domain)
        }
        return value
    }

    /// Length and invisible-character counts preserve mismatch evidence without retaining text.
    static func textShape(_ value: String, label: String, domain: String) -> String {
        let scalars = value.unicodeScalars
        let whitespaceCount = scalars.filter(\.properties.isWhitespace).count
        let nonASCIIWhitespaceCount = scalars.filter {
            $0.properties.isWhitespace && $0 != " " && $0 != "\n" && $0 != "\t"
        }.count
        let formatCount = scalars.filter { $0.properties.generalCategory == .format }.count
        return "\(label)Chars=\(value.count) \(label)UTF16=\(value.utf16.count)"
            + " \(label)Whitespace=\(whitespaceCount)"
            + " \(label)NonASCIIWhitespace=\(nonASCIIWhitespaceCount)"
            + " \(label)Format=\(formatCount)"
            + " \(label)Hash=\(fingerprint(value, domain: domain))"
    }

    private static let ipsRedactedKeys: Set<String> = [
        "userid",
        "username",
        "user",
        "hostname",
        "machinename",
        "computername",
        "devicename",
        "device_name",
        "udid",
        "deviceid",
        "device_id",
        "hardwareuuid",
        "hardware_uuid",
        "bootsessionuuid",
        // Stable per-machine identifier in every .ips header and body.
        "crashreporterkey",
        // Per-boot sleep/wake identifier; correlates reports from one machine.
        "sleepwakeuuid",
        "serialnumber",
        "serial_number",
        "macaddress",
        "mac_address",
        "ipaddress",
        "ip_address",
        "homedirectory",
        "home_directory"
    ]

    private static let usersHomePathRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?:/private)?/Users/[^/\s"':,;)}\]]+"#,
        options: []
    )

    /// Redacts macOS user home directory prefixes and host/user-identifying fields from a one-
    /// or two-object `.ips` JSON report while keeping stack frames, exception metadata, and
    /// binary names intact.
    ///
    /// Re-encodes a two-object report as a one-line JSON header followed by a pretty-printed
    /// JSON body with sorted keys. Returns `nil` if decoding or re-encoding fails so callers
    /// fail closed instead of attaching raw bytes.
    static func redactIPSReportData(
        _ data: Data,
        homeDirectoryPath: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> Data? {
        guard let objects = UncleanExitSentinel.decodeJSONObjects(data), !objects.isEmpty else {
            return nil
        }

        let homePaths = normalizedHomePaths(from: homeDirectoryPath)
        let redactedObjects = objects.map { redactIPSDictionary($0, homePaths: homePaths) }

        do {
            if redactedObjects.count == 1 {
                guard JSONSerialization.isValidJSONObject(redactedObjects[0]) else { return nil }
                return try JSONSerialization.data(
                    withJSONObject: redactedObjects[0],
                    options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                )
            }

            let header = redactedObjects[0]
            let body = redactedObjects[1]
            guard JSONSerialization.isValidJSONObject(header),
                  JSONSerialization.isValidJSONObject(body)
            else {
                return nil
            }
            let headerData = try JSONSerialization.data(
                withJSONObject: header,
                options: [.sortedKeys, .withoutEscapingSlashes]
            )
            let bodyData = try JSONSerialization.data(
                withJSONObject: body,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
            var output = Data()
            output.reserveCapacity(headerData.count + 1 + bodyData.count)
            output.append(headerData)
            output.append(0x0A)
            output.append(bodyData)
            return output
        } catch {
            return nil
        }
    }

    private static func normalizedHomePaths(from rawPath: String) -> [String] {
        let candidates = [
            rawPath,
            URL(fileURLWithPath: rawPath).standardizedFileURL.path
        ]
        var unique: [String] = []
        for candidate in candidates {
            var trimmed = candidate
            while trimmed.count > 1 && trimmed.hasSuffix("/") {
                trimmed.removeLast()
            }
            guard trimmed.count > 1, !unique.contains(trimmed) else { continue }
            unique.append(trimmed)
        }
        return unique.sorted { $0.count > $1.count }
    }

    private static func redactIPSDictionary(
        _ dictionary: [String: Any],
        homePaths: [String]
    ) -> [String: Any] {
        var result: [String: Any] = [:]
        result.reserveCapacity(dictionary.count)
        for (key, value) in dictionary {
            if ipsRedactedKeys.contains(key.lowercased()) {
                result[key] = "<redacted>"
            } else {
                result[key] = redactIPSValue(value, homePaths: homePaths)
            }
        }
        return result
    }

    private static func redactIPSValue(_ value: Any, homePaths: [String]) -> Any {
        if let dict = value as? [String: Any] {
            return redactIPSDictionary(dict, homePaths: homePaths)
        }
        if let array = value as? [Any] {
            return array.map { redactIPSValue($0, homePaths: homePaths) }
        }
        if let string = value as? String {
            return redactHomePaths(in: string, homePaths: homePaths)
        }
        return value
    }

    private static func redactHomePaths(in value: String, homePaths: [String]) -> String {
        var result = value
        for homePath in homePaths {
            let prefix = homePath + "/"
            if result.contains(prefix) {
                result = result.replacingOccurrences(of: prefix, with: "/Users/<redacted>/")
            }
            if result.contains(homePath) {
                let escaped = NSRegularExpression.escapedPattern(for: homePath)
                if let regex = try? NSRegularExpression(
                    pattern: escaped + #"(?=$|[^A-Za-z0-9._-])"#,
                    options: []
                ) {
                    let range = NSRange(result.startIndex..<result.endIndex, in: result)
                    result = regex.stringByReplacingMatches(
                        in: result,
                        options: [],
                        range: range,
                        withTemplate: "/Users/<redacted>"
                    )
                }
            }
        }
        if let usersHomePathRegex {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = usersHomePathRegex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: "/Users/<redacted>"
            )
        }
        return result
    }
}
