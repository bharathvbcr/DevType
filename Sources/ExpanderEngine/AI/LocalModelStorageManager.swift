import CryptoKit
import Foundation

/// Fallback prompt template family used only when a GGUF file lacks embedded chat template metadata.
public enum LocalModelChatTemplate: String, Equatable, Sendable {
    /// ChatML (`<|im_start|>...<|im_end|>`), used by Qwen 2.5 Instruct models.
    case chatML
    /// Llama 3 / 3.2 Instruct (`<|begin_of_text|><|start_header_id|>...<|eot_id|>`).
    case llama3

    public func format(systemInstructions: String, userPrompt: String) -> String {
        switch self {
        case .chatML:
            return AITransformPipeline.formatChatMLPrompt(
                systemInstructions: systemInstructions,
                userPrompt: userPrompt
            )
        case .llama3:
            return AITransformPipeline.formatLlama3Prompt(
                systemInstructions: systemInstructions,
                userPrompt: userPrompt
            )
        }
    }
}

/// Curated quantized GGUF model offered by DevType's built-in model manager.
public struct CuratedLocalModel: Identifiable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let quantization: String
    public let parameterSummary: String
    public let recommendedRAMGB: Int
    public let byteCount: Int64
    public let contextSize: Int
    public let downloadURL: URL
    public let sha256: String
    public let filename: String
    public let isRecommended: Bool
    public let fallbackChatTemplate: LocalModelChatTemplate

    public init(
        id: String,
        displayName: String,
        quantization: String,
        parameterSummary: String,
        recommendedRAMGB: Int,
        byteCount: Int64,
        contextSize: Int,
        downloadURL: URL,
        sha256: String,
        filename: String,
        isRecommended: Bool = false,
        fallbackChatTemplate: LocalModelChatTemplate = .chatML
    ) {
        self.id = id
        self.displayName = displayName
        self.quantization = quantization
        self.parameterSummary = parameterSummary
        self.recommendedRAMGB = recommendedRAMGB
        self.byteCount = byteCount
        self.contextSize = contextSize
        self.downloadURL = downloadURL
        self.sha256 = sha256
        self.filename = filename
        self.isRecommended = isRecommended
        self.fallbackChatTemplate = fallbackChatTemplate
    }

    /// Human-readable disk footprint (e.g. "2.1 GB").
    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
    }
}

/// Lifecycle state of a curated model on disk.
public enum LocalModelDownloadState: Equatable, Sendable {
    case notDownloaded
    case downloading(progress: Double)
    case verifying
    case installed(byteCount: Int64)
    case failed(String)

    public var isInstalled: Bool {
        if case .installed = self { return true }
        return false
    }

    public var isDownloading: Bool {
        switch self {
        case .downloading, .verifying:
            return true
        case .notDownloaded, .installed, .failed:
            return false
        }
    }
}

/// Errors raised while downloading, verifying, or managing local GGUF model files.
public enum LocalModelStorageError: Error, Equatable, Sendable {
    case unknownModel(String)
    case insecureURL
    case redirectRejected
    case downloadBudgetExceeded
    case httpError(Int)
    case checksumMismatch(expected: String, actual: String)
    case sizeMismatch(expected: Int64, actual: Int64)
    case cancelled
    case ioFailure(String)
}

/// Notification posted on the main queue whenever installed model availability changes
/// (download completed, download failed, model deleted, or active model switched).
public extension Notification.Name {
    static let devTypeLocalModelAvailabilityDidChange = Notification.Name(
        "devtype.ai.localModelAvailabilityDidChange"
    )
}

/// Manages curated quantized GGUF model downloads, SHA-256 verification, progress tracking,
/// cancellation, and disk reclamation inside Application Support.
public final class LocalModelStorageManager: @unchecked Sendable {
    public static let shared = LocalModelStorageManager()

    /// Curated on-device quantized models pinned to immutable Hugging Face revisions.
    public static let defaultCatalog: [CuratedLocalModel] = {
        let qwen3BURL = URL(
            string: "https://huggingface.co/Qwen/Qwen2.5-3B-Instruct-GGUF/resolve/e46520d7e319325148b78769f900f159e9045a7c/qwen2.5-3b-instruct-q4_k_m.gguf"
        )
        let qwen15BURL = URL(
            string: "https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF/resolve/c8064a17d4781f953953d5646f4389859e0d12a7/qwen2.5-1.5b-instruct-q4_k_m.gguf"
        )
        let llama3BURL = URL(
            string: "https://huggingface.co/bartowski/Llama-3.2-3B-Instruct-GGUF/resolve/5ab33fa94d1d04e447119518819694c514780d98/Llama-3.2-3B-Instruct-Q4_K_M.gguf"
        )

        var models: [CuratedLocalModel] = []
        if let url = qwen3BURL {
            models.append(
                CuratedLocalModel(
                    id: "qwen2.5-3b-instruct-q4_k_m",
                    displayName: "Qwen 2.5 3B Instruct",
                    quantization: "Q4_K_M",
                    parameterSummary: "3B",
                    recommendedRAMGB: 8,
                    byteCount: 2_104_932_736,
                    contextSize: 8_192,
                    downloadURL: url,
                    sha256: "626b4a6678b86442240e33df819e00132d3ba7dddfe1cdc4fbb17938847952a7",
                    filename: "qwen2.5-3b-instruct-q4_k_m.gguf",
                    isRecommended: true,
                    fallbackChatTemplate: .chatML
                )
            )
        }
        if let url = qwen15BURL {
            models.append(
                CuratedLocalModel(
                    id: "qwen2.5-1.5b-instruct-q4_k_m",
                    displayName: "Qwen 2.5 1.5B Instruct (Compact)",
                    quantization: "Q4_K_M",
                    parameterSummary: "1.5B",
                    recommendedRAMGB: 8,
                    byteCount: 1_117_320_736,
                    contextSize: 8_192,
                    downloadURL: url,
                    sha256: "6a1a2eb6d15622bf3c96857206351ba97e1af16c30d7a74ee38970f434e9407e",
                    filename: "qwen2.5-1.5b-instruct-q4_k_m.gguf",
                    isRecommended: false,
                    fallbackChatTemplate: .chatML
                )
            )
        }
        if let url = llama3BURL {
            models.append(
                CuratedLocalModel(
                    id: "llama-3.2-3b-instruct-q4_k_m",
                    displayName: "Llama 3.2 3B Instruct",
                    quantization: "Q4_K_M",
                    parameterSummary: "3B",
                    recommendedRAMGB: 8,
                    byteCount: 2_019_377_696,
                    contextSize: 8_192,
                    downloadURL: url,
                    sha256: "6c1a2b41161032677be168d354123594c0e6e67d2b9227c84f296ad037c728ff",
                    filename: "Llama-3.2-3B-Instruct-Q4_K_M.gguf",
                    isRecommended: false,
                    fallbackChatTemplate: .llama3
                )
            )
        }
        return models
    }()

    public let catalog: [CuratedLocalModel]
    public let modelsDirectory: URL

    private let lock = NSLock()
    private let sessionConfiguration: URLSessionConfiguration
    private let allowedHosts: Set<String>
    private var states: [String: LocalModelDownloadState] = [:]
    private var activeTasks: [String: Task<URL, Error>] = [:]
    private var observers: [UUID: @Sendable (String, LocalModelDownloadState) -> Void] = [:]

    public init(
        catalog: [CuratedLocalModel] = LocalModelStorageManager.defaultCatalog,
        modelsDirectory: URL = SupportDirectory.localModels,
        sessionConfiguration: URLSessionConfiguration? = nil,
        allowedHosts: Set<String> = ["huggingface.co", "hf.co"]
    ) {
        self.catalog = catalog
        self.modelsDirectory = modelsDirectory
        self.sessionConfiguration = sessionConfiguration ?? Self.makeEphemeralSessionConfiguration()
        self.allowedHosts = allowedHosts
    }

    public static func makeEphemeralSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 60 * 60
        return config
    }

    // MARK: - Catalog & Disk Inspection

    public func model(withID id: String) -> CuratedLocalModel? {
        catalog.first { $0.id == id }
    }

    public func fileURL(for model: CuratedLocalModel) -> URL {
        modelsDirectory.appendingPathComponent(model.filename, isDirectory: false)
    }

    /// Returns whether the model file is installed on disk with its expected byte count.
    public func isInstalled(modelID: String) -> Bool {
        guard let model = model(withID: modelID) else { return false }
        let path = fileURL(for: model).path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? NSNumber else {
            return false
        }
        return size.int64Value == model.byteCount
    }

    /// Returns the currently selected installed model, or falls back to the first installed model.
    public func resolvedInstalledModel(preferredID: String? = AIPreferences.selectedLocalModelID) -> CuratedLocalModel? {
        if let preferredID,
           let preferred = model(withID: preferredID),
           isInstalled(modelID: preferred.id) {
            return preferred
        }
        return catalog.first { isInstalled(modelID: $0.id) }
    }

    /// Returns true when at least one verified curated model is installed on disk.
    public var hasInstalledModel: Bool {
        resolvedInstalledModel() != nil
    }

    /// Returns total disk space currently occupied by installed local models.
    public func totalInstalledBytes() -> Int64 {
        catalog.reduce(into: Int64(0)) { total, model in
            let url = fileURL(for: model)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber {
                total += size.int64Value
            }
        }
    }

    public func state(for modelID: String) -> LocalModelDownloadState {
        let inMemory: LocalModelDownloadState? = lock.withLock { states[modelID] }
        if let inMemory {
            if case .installed = inMemory, !isInstalled(modelID: modelID) {
                return .notDownloaded
            }
            return inMemory
        }
        if let model = model(withID: modelID), isInstalled(modelID: modelID) {
            return .installed(byteCount: model.byteCount)
        }
        return .notDownloaded
    }

    @discardableResult
    public func addObserver(
        _ observer: @escaping @Sendable (String, LocalModelDownloadState) -> Void
    ) -> UUID {
        let token = UUID()
        lock.withLock { observers[token] = observer }
        return token
    }

    public func removeObserver(_ token: UUID) {
        lock.withLock { _ = observers.removeValue(forKey: token) }
    }

    // MARK: - Download, Verification, Cancellation, Deletion

    /// Validates that a download or redirect URL uses HTTPS and targets an allowlisted host.
    public func allowsDownloadURL(_ url: URL) -> Bool {
        guard url.baseURL == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              components.port == nil || components.port == 443,
              let host = components.host?.lowercased() else {
            return false
        }
        return allowedHosts.contains { allowed in
            host == allowed || host.hasSuffix("." + allowed)
        }
    }

    /// Downloads a curated model over HTTPS, verifies its exact byte count and SHA-256 checksum,
    /// and atomically installs it into Application Support.
    @discardableResult
    public func downloadModel(
        id modelID: String,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        guard let model = model(withID: modelID) else {
            throw LocalModelStorageError.unknownModel(modelID)
        }
        guard allowsDownloadURL(model.downloadURL) else {
            updateState(.failed("Insecure download URL"), for: modelID)
            throw LocalModelStorageError.insecureURL
        }

        if isInstalled(modelID: modelID) {
            let existing = fileURL(for: model)
            if (try? Self.verifyFile(at: existing, expectedBytes: model.byteCount, expectedSHA256: model.sha256)) != nil {
                updateState(.installed(byteCount: model.byteCount), for: modelID)
                return existing
            }
        }

        // Coalesce concurrent requests for the same model ID.
        if let existingTask: Task<URL, Error> = lock.withLock({ activeTasks[modelID] }) {
            return try await existingTask.value
        }

        let task = Task<URL, Error> {
            defer {
                self.lock.withLock { _ = self.activeTasks.removeValue(forKey: modelID) }
            }
            return try await self.performDownload(model: model, onProgress: onProgress)
        }
        lock.withLock { activeTasks[modelID] = task }

        do {
            let installedURL = try await task.value
            if AIPreferences.selectedLocalModelID == nil {
                AIPreferences.selectedLocalModelID = model.id
            }
            notifyAvailabilityChanged()
            return installedURL
        } catch is CancellationError {
            updateState(.notDownloaded, for: modelID)
            throw LocalModelStorageError.cancelled
        } catch let error as LocalModelStorageError {
            if case .cancelled = error {
                updateState(.notDownloaded, for: modelID)
            } else {
                updateState(.failed(Self.describe(error)), for: modelID)
            }
            throw error
        } catch {
            updateState(.failed(error.localizedDescription), for: modelID)
            throw LocalModelStorageError.ioFailure(error.localizedDescription)
        }
    }

    /// Cancels an in-flight model download and cleans up temporary data.
    public func cancelDownload(modelID: String) {
        let running: Task<URL, Error>? = lock.withLock {
            let task = activeTasks.removeValue(forKey: modelID)
            states[modelID] = .notDownloaded
            return task
        }
        running?.cancel()
        updateState(.notDownloaded, for: modelID)
    }

    /// Deletes an installed model from Application Support to reclaim disk space and updates
    /// AI availability immediately.
    public func deleteModel(id modelID: String) throws {
        cancelDownload(modelID: modelID)
        guard let model = model(withID: modelID) else {
            throw LocalModelStorageError.unknownModel(modelID)
        }
        let target = fileURL(for: model)
        if FileManager.default.fileExists(atPath: target.path) {
            do {
                try FileManager.default.removeItem(at: target)
            } catch {
                throw LocalModelStorageError.ioFailure(error.localizedDescription)
            }
        }
        if AIPreferences.selectedLocalModelID == modelID {
            AIPreferences.selectedLocalModelID = resolvedInstalledModel(preferredID: nil)?.id
        }
        updateState(.notDownloaded, for: modelID)
        notifyAvailabilityChanged()
    }

    /// Computes SHA-256 of a file on disk in bounded 1 MiB chunks with cooperative cancellation.
    public static func sha256Hex(of fileURL: URL) throws -> (digest: String, byteCount: Int64) {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        var totalBytes: Int64 = 0
        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            totalBytes += Int64(chunk.count)
            hasher.update(data: chunk)
        }
        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (hex, totalBytes)
    }

    /// Verifies exact file size and SHA-256 digest before accepting downloaded weights.
    public static func verifyFile(
        at fileURL: URL,
        expectedBytes: Int64,
        expectedSHA256: String
    ) throws {
        let (digest, actualBytes) = try sha256Hex(of: fileURL)
        guard actualBytes == expectedBytes else {
            throw LocalModelStorageError.sizeMismatch(expected: expectedBytes, actual: actualBytes)
        }
        guard digest.caseInsensitiveCompare(expectedSHA256) == .orderedSame else {
            throw LocalModelStorageError.checksumMismatch(
                expected: expectedSHA256.lowercased(),
                actual: digest.lowercased()
            )
        }
    }

    // MARK: - Private Download Implementation

    private func performDownload(
        model: CuratedLocalModel,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        try Task.checkCancellation()
        updateState(.downloading(progress: 0), for: model.id)

        try FileManager.default.createDirectory(
            at: modelsDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let delegate = ModelDownloadDelegate(
            maximumBytes: model.byteCount,
            allowsRedirect: { [weak self] url in
                self?.allowsDownloadURL(url) ?? false
            },
            onProgress: { [weak self] progress in
                self?.updateState(.downloading(progress: progress), for: model.id)
                onProgress?(progress)
            }
        )
        let session = URLSession(
            configuration: sessionConfiguration,
            delegate: delegate,
            delegateQueue: nil
        )
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: model.downloadURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let (tempLocation, response): (URL, URLResponse)
        do {
            (tempLocation, response) = try await session.download(for: request, delegate: delegate)
        } catch is CancellationError {
            throw LocalModelStorageError.cancelled
        } catch let urlError as URLError where urlError.code == .cancelled {
            if delegate.rejectedRedirect {
                throw LocalModelStorageError.redirectRejected
            }
            if delegate.exceededBudget {
                throw LocalModelStorageError.downloadBudgetExceeded
            }
            throw LocalModelStorageError.cancelled
        }

        defer {
            try? FileManager.default.removeItem(at: tempLocation)
        }

        if delegate.rejectedRedirect {
            throw LocalModelStorageError.redirectRejected
        }
        if delegate.exceededBudget {
            throw LocalModelStorageError.downloadBudgetExceeded
        }
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw LocalModelStorageError.httpError(http.statusCode)
        }

        try Task.checkCancellation()
        updateState(.verifying, for: model.id)

        // Stage inside the destination directory before verification so the final rename is atomic.
        let stagedURL = modelsDirectory.appendingPathComponent(
            ".\(model.filename).\(UUID().uuidString).part",
            isDirectory: false
        )
        defer {
            try? FileManager.default.removeItem(at: stagedURL)
        }
        try FileManager.default.moveItem(at: tempLocation, to: stagedURL)

        try await Task.detached(priority: .utility) {
            try Self.verifyFile(
                at: stagedURL,
                expectedBytes: model.byteCount,
                expectedSHA256: model.sha256
            )
        }.value

        try Task.checkCancellation()

        let finalURL = fileURL(for: model)
        if FileManager.default.fileExists(atPath: finalURL.path) {
            try FileManager.default.removeItem(at: finalURL)
        }
        try FileManager.default.moveItem(at: stagedURL, to: finalURL)

        updateState(.installed(byteCount: model.byteCount), for: model.id)
        DevTypeLog.store.info(
            "[AI] local model verified and installed id=\(model.id, privacy: .public) bytes=\(model.byteCount, privacy: .public)"
        )
        return finalURL
    }

    private func updateState(_ state: LocalModelDownloadState, for modelID: String) {
        let currentObservers: [@Sendable (String, LocalModelDownloadState) -> Void] = lock.withLock {
            states[modelID] = state
            return Array(observers.values)
        }
        for observer in currentObservers {
            observer(modelID, state)
        }
    }

    private func notifyAvailabilityChanged() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(
                name: .devTypeLocalModelAvailabilityDidChange,
                object: self
            )
        }
    }

    private static func describe(_ error: LocalModelStorageError) -> String {
        switch error {
        case .unknownModel(let id):
            return "Unknown model: \(id)"
        case .insecureURL:
            return "Download URL must use HTTPS on an allowlisted host."
        case .redirectRejected:
            return "Download redirect was rejected."
        case .downloadBudgetExceeded:
            return "Download exceeded expected model size."
        case .httpError(let code):
            return "HTTP error \(code)"
        case .checksumMismatch:
            return "SHA-256 checksum verification failed."
        case .sizeMismatch:
            return "Downloaded file size did not match manifest."
        case .cancelled:
            return "Download cancelled."
        case .ioFailure(let message):
            return message
        }
    }
}

/// Enforces HTTPS redirect allowlist, strict byte budget, and live progress reporting.
private final class ModelDownloadDelegate: NSObject, URLSessionTaskDelegate, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let maximumBytes: Int64
    private let allowsRedirect: @Sendable (URL) -> Bool
    private let onProgress: @Sendable (Double) -> Void
    private var didRejectRedirect = false
    private var didExceedBudget = false

    var rejectedRedirect: Bool { lock.withLock { didRejectRedirect } }
    var exceededBudget: Bool { lock.withLock { didExceedBudget } }

    init(
        maximumBytes: Int64,
        allowsRedirect: @escaping @Sendable (URL) -> Bool,
        onProgress: @escaping @Sendable (Double) -> Void
    ) {
        self.maximumBytes = maximumBytes
        self.allowsRedirect = allowsRedirect
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let target = request.url, allowsRedirect(target) else {
            lock.withLock { didRejectRedirect = true }
            task.cancel()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if totalBytesWritten > maximumBytes
            || (totalBytesExpectedToWrite > 0 && totalBytesExpectedToWrite > maximumBytes) {
            lock.withLock { didExceedBudget = true }
            downloadTask.cancel()
            return
        }
        let denominator = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : maximumBytes
        guard denominator > 0 else { return }
        let ratio = min(1.0, max(0.0, Double(totalBytesWritten) / Double(denominator)))
        onProgress(ratio)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // Ownership of the downloaded file is returned by `session.download(for:delegate:)`.
    }
}
