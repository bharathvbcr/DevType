import CryptoKit
import Foundation

public enum UpdateDownloadError: Error, Equatable, Sendable {
    case missingAssets
    case offline
    case timedOut
    case httpError(status: Int)
    case disallowedRedirect
    case fileTooLarge
    case invalidChecksumFile
    case checksumMismatch
    case ioError
    case cancelled

    /// Short, non-technical sentence for alerts. Never includes a URL or raw payload.
    public var userMessage: String {
        switch self {
        case .missingAssets:
            return "The release did not include a verifiable disk image and checksum."
        case .offline:
            return "No internet connection."
        case .timedOut:
            return "The download timed out."
        case .httpError(let status):
            return "GitHub returned an error (HTTP \(status))."
        case .disallowedRedirect:
            return "The download redirected to an untrusted host."
        case .fileTooLarge:
            return "The downloaded file exceeded the expected size limit."
        case .invalidChecksumFile:
            return "The release checksum file could not be read."
        case .checksumMismatch:
            return "The downloaded disk image failed SHA-256 verification and was discarded."
        case .ioError:
            return "Could not save the downloaded update to a temporary folder."
        case .cancelled:
            return "The download was cancelled."
        }
    }
}

/// Downloads an allowlisted GitHub Release DMG and its companion `.dmg.sha256` file into a
/// temporary directory and verifies the digest via `CryptoKit.SHA256` before returning the
/// local DMG URL.
///
/// DevType never silently overwrites `DevType.app` in place for ad-hoc signed builds: once
/// verified, the caller opens the mounted DMG in Finder so the user drags `DevType.app` into
/// Applications on the path macOS expects.
public actor UpdateDownloader {

    public static let shared = UpdateDownloader()

    /// Companion `.dmg.sha256` files are a single `shasum -a 256` line (~90 bytes).
    public static let maximumChecksumBytes = 4 * 1024

    /// Generous upper bound for a release DMG to stop a malfunctioning or hostile response.
    public static let maximumDMGBytes: Int64 = 512 * 1024 * 1024

    private static let hashChunkSize = 64 * 1024

    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.waitsForConnectivity = false
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 300
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.httpShouldSetCookies = false
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            self.session = URLSession(
                configuration: config,
                delegate: GitHubRedirectGuardDelegate(),
                delegateQueue: nil
            )
        }
    }

    // MARK: - Download & verify

    /// Downloads the release's DMG and `.dmg.sha256` into a unique temporary directory,
    /// verifies the SHA-256 digest with `CryptoKit`, and returns the verified DMG URL.
    ///
    /// On any failure, the temporary directory is removed before throwing so partial or
    /// tampered files are never left behind.
    public func downloadAndVerify(
        release: ReleaseInfo,
        destinationRoot: URL? = nil
    ) async throws -> URL {
        guard let dmgURL = release.dmgAssetURL,
              let checksumURL = release.checksumAssetURL else {
            throw UpdateDownloadError.missingAssets
        }

        let expectedFilename = "DevType-\(release.version.releaseCore).dmg"
        let fm = FileManager.default
        let root = destinationRoot ?? fm.temporaryDirectory
        let stagingDir = root.appendingPathComponent(
            "devtype-update-\(release.version.releaseCore)-\(UUID().uuidString)",
            isDirectory: true
        )

        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        } catch {
            throw UpdateDownloadError.ioError
        }

        do {
            let checksumData = try await fetchBoundedData(
                from: checksumURL,
                maximumBytes: Self.maximumChecksumBytes
            )
            _ = try Self.parseExpectedSHA256(
                from: checksumData,
                expectedFilename: expectedFilename
            )

            let localDMGURL = stagingDir.appendingPathComponent(expectedFilename)
            try await downloadFile(from: dmgURL, to: localDMGURL)

            try Self.verifyDMG(
                at: localDMGURL,
                checksumData: checksumData,
                expectedFilename: expectedFilename
            )

            let localChecksumURL = stagingDir.appendingPathComponent("\(expectedFilename).sha256")
            try? checksumData.write(to: localChecksumURL, options: .atomic)
            return localDMGURL
        } catch {
            try? fm.removeItem(at: stagingDir)
            throw error
        }
    }

    // MARK: - Networking

    private func makeRequest(url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 30
        request.setValue("DevType", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func fetchBoundedData(from url: URL, maximumBytes: Int) async throws -> Data {
        let request = makeRequest(url: url)
        let stream: URLSession.AsyncBytes
        let response: URLResponse
        do {
            (stream, response) = try await session.bytes(for: request)
        } catch {
            throw Self.classifyTransportError(error)
        }

        try Self.validateHTTPResponse(response)
        if response.expectedContentLength > Int64(maximumBytes) {
            stream.task.cancel()
            throw UpdateDownloadError.fileTooLarge
        }

        var data = Data()
        do {
            for try await byte in stream {
                if Task.isCancelled {
                    stream.task.cancel()
                    throw UpdateDownloadError.cancelled
                }
                data.append(byte)
                if data.count > maximumBytes {
                    stream.task.cancel()
                    throw UpdateDownloadError.fileTooLarge
                }
            }
        } catch let error as UpdateDownloadError {
            throw error
        } catch {
            throw Self.classifyTransportError(error)
        }
        return data
    }

    private func downloadFile(from url: URL, to destination: URL) async throws {
        let request = makeRequest(url: url)
        let tempURL: URL
        let response: URLResponse
        do {
            (tempURL, response) = try await session.download(for: request)
        } catch {
            throw Self.classifyTransportError(error)
        }

        let fm = FileManager.default
        defer {
            if fm.fileExists(atPath: tempURL.path) {
                try? fm.removeItem(at: tempURL)
            }
        }

        try Self.validateHTTPResponse(response)

        if response.expectedContentLength > Self.maximumDMGBytes {
            throw UpdateDownloadError.fileTooLarge
        }

        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try fm.attributesOfItem(atPath: tempURL.path)
        } catch {
            throw UpdateDownloadError.ioError
        }
        if let size = attributes[.size] as? Int64, size > Self.maximumDMGBytes {
            throw UpdateDownloadError.fileTooLarge
        }

        do {
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: tempURL, to: destination)
        } catch {
            throw UpdateDownloadError.ioError
        }
    }

    private static func validateHTTPResponse(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw UpdateDownloadError.ioError
        }
        guard (200...299).contains(http.statusCode) else {
            throw UpdateDownloadError.httpError(status: http.statusCode)
        }
    }

    private static func classifyTransportError(_ error: Error) -> UpdateDownloadError {
        if let downloadError = error as? UpdateDownloadError {
            return downloadError
        }
        if error is CancellationError {
            return .cancelled
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed:
                return .offline
            case .timedOut:
                return .timedOut
            case .cancelled:
                return .cancelled
            case .unsupportedURL, .httpTooManyRedirects, .redirectToNonExistentLocation:
                return .disallowedRedirect
            default:
                return .ioError
            }
        }
        return .ioError
    }

    // MARK: - SHA-256 parsing & verification

    /// Parses a single-line `shasum -a 256` file (`<64-hex>  DevType-<version>.dmg`) and
    /// verifies that the filename matches `expectedFilename`.
    public static func parseExpectedSHA256(
        from data: Data,
        expectedFilename: String
    ) throws -> String {
        guard let raw = String(data: data, encoding: .utf8) else {
            throw UpdateDownloadError.invalidChecksumFile
        }
        let lines = raw
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard lines.count == 1, let line = lines.first else {
            throw UpdateDownloadError.invalidChecksumFile
        }

        guard let splitIndex = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else {
            throw UpdateDownloadError.invalidChecksumFile
        }
        let digestPart = String(line[..<splitIndex]).lowercased()
        var filenamePart = String(line[splitIndex...]).trimmingCharacters(in: .whitespaces)
        if filenamePart.hasPrefix("*") {
            filenamePart.removeFirst()
        }

        guard digestPart.count == 64,
              digestPart.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              filenamePart == expectedFilename,
              !filenamePart.contains("/") else {
            throw UpdateDownloadError.invalidChecksumFile
        }
        return digestPart
    }

    /// Computes the lowercase hex SHA-256 digest of a file on disk using streaming `CryptoKit`.
    public static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch {
            throw UpdateDownloadError.ioError
        }
        defer { try? handle.close() }

        var hasher = SHA256()
        while true {
            let chunk: Data?
            do {
                chunk = try handle.read(upToCount: hashChunkSize)
            } catch {
                throw UpdateDownloadError.ioError
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Verifies that the DMG at `dmgURL` matches the digest recorded in `checksumData`.
    public static func verifyDMG(
        at dmgURL: URL,
        checksumData: Data,
        expectedFilename: String
    ) throws {
        let expected = try parseExpectedSHA256(
            from: checksumData,
            expectedFilename: expectedFilename
        )
        let actual = try sha256Hex(ofFileAt: dmgURL)
        guard actual == expected else {
            throw UpdateDownloadError.checksumMismatch
        }
    }

    /// Allowlist for GitHub Release download redirects (`github.com` and `*.githubusercontent.com` over HTTPS).
    static func isAllowedDownloadHost(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        return host == "github.com" || host.hasSuffix(".githubusercontent.com")
    }
}

private final class GitHubRedirectGuardDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard UpdateDownloader.isAllowedDownloadHost(request.url) else {
            task.cancel()
            completionHandler(nil)
            return
        }
        var sanitized = request
        sanitized.setValue("DevType", forHTTPHeaderField: "User-Agent")
        completionHandler(sanitized)
    }
}
