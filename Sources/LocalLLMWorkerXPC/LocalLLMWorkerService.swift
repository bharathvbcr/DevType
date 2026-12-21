import CryptoKit
import Foundation
import LocalLLMRuntime

/// `NSXPCListenerDelegate` hosting `LlamaCppLocalLLMRuntime` (or an injected test engine)
/// inside the isolated `com.devtype.llm-worker` XPC service process.
public final class LocalLLMWorkerServiceDelegate: NSObject, NSXPCListenerDelegate, @unchecked Sendable {
    private let engineFactory: @Sendable () -> any LocalLLMRuntimeEngine

    public init(
        engineFactory: @escaping @Sendable () -> any LocalLLMRuntimeEngine = {
            LlamaCppLocalLLMRuntime()
        }
    ) {
        self.engineFactory = engineFactory
        super.init()
    }

    public func listener(
        _ listener: NSXPCListener,
        shouldAcceptNewConnection newConnection: NSXPCConnection
    ) -> Bool {
        let serviceInterface = NSXPCInterface(with: LocalLLMWorkerServiceProtocol.self)
        let clientInterface = NSXPCInterface(with: LocalLLMWorkerClientProtocol.self)
        let handler = LocalLLMWorkerServiceHandler(
            engine: engineFactory(),
            connection: newConnection
        )

        newConnection.exportedInterface = serviceInterface
        newConnection.exportedObject = handler
        newConnection.remoteObjectInterface = clientInterface
        newConnection.invalidationHandler = {
            handler.handleConnectionInvalidated()
        }
        newConnection.interruptionHandler = {
            handler.handleConnectionInvalidated()
        }
        newConnection.resume()
        return true
    }
}

/// Concrete XPC endpoint handler executing verified GGUF loads, streaming token generation,
/// cooperative cancellation, model unload, and process-level RSS snapshots.
public final class LocalLLMWorkerServiceHandler: NSObject, LocalLLMWorkerServiceProtocol, @unchecked Sendable {
    private let engine: any LocalLLMRuntimeEngine
    private weak var connection: NSXPCConnection?
    private let lock = NSLock()
    private var activeGenerations: [String: Task<Void, Never>] = [:]
    private var verifiedDigestsByPath: [String: (byteCount: Int64, sha256: String)] = [:]
    private var lastLoadMilliseconds: Int64 = 0
    private var lastDecodeMilliseconds: Int64 = 0
    private var lastGeneratedTokens: Int = 0

    public init(
        engine: any LocalLLMRuntimeEngine = LlamaCppLocalLLMRuntime(),
        connection: NSXPCConnection? = nil
    ) {
        self.engine = engine
        self.connection = connection
        super.init()
    }

    public func handleConnectionInvalidated() {
        let tasksToCancel: [Task<Void, Never>] = lock.withLock {
            let tasks = Array(activeGenerations.values)
            activeGenerations.removeAll()
            return tasks
        }
        for task in tasksToCancel {
            task.cancel()
        }
        Task {
            await self.engine.unloadModel()
        }
    }

    public func checkLibraryAvailability(withReply reply: @escaping (Bool) -> Void) {
        reply(engine.isLibraryAvailable())
    }

    public func loadModel(
        atPath path: String,
        expectedByteCount: Int64,
        expectedSHA256: String,
        contextSize: Int,
        withReply reply: @escaping (Int, Int, Int64, String?) -> Void
    ) {
        let trimmedPath = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedDigest = expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        guard !trimmedPath.isEmpty,
              expectedByteCount > 0,
              Self.isValidSHA256Hex(normalizedDigest),
              trimmedPath.lowercased().hasSuffix(".gguf") else {
            reply(1, 0, 0, LocalLLMWorkerErrorCode.invalidModelFile)
            return
        }

        let modelURL = URL(fileURLWithPath: trimmedPath).standardizedFileURL
        Task.detached(priority: .userInitiated) {
            let startedAt = DispatchTime.now().uptimeNanoseconds
            do {
                let alreadyVerified: Bool = self.lock.withLock {
                    guard let cached = self.verifiedDigestsByPath[modelURL.path] else {
                        return false
                    }
                    return cached.byteCount == expectedByteCount && cached.sha256 == normalizedDigest
                }
                if !alreadyVerified {
                    try Self.verifyGGUFFile(
                        at: modelURL,
                        expectedByteCount: expectedByteCount,
                        expectedSHA256: normalizedDigest
                    )
                    self.lock.withLock {
                        self.verifiedDigestsByPath[modelURL.path] = (expectedByteCount, normalizedDigest)
                    }
                }

                try await self.engine.loadModel(at: modelURL, contextSize: contextSize)
                let resolvedContext = await self.engine.contextSize()
                let loadMs = Int64((DispatchTime.now().uptimeNanoseconds &- startedAt) / 1_000_000)
                self.lock.withLock {
                    self.lastLoadMilliseconds = max(0, loadMs)
                }
                reply(0, resolvedContext, max(0, loadMs), nil)
            } catch {
                let loadMs = Int64((DispatchTime.now().uptimeNanoseconds &- startedAt) / 1_000_000)
                reply(1, 0, max(0, loadMs), LocalLLMWorkerErrorCode.wireCode(for: error))
            }
        }
    }

    public func generate(
        requestID: String,
        prompt: String,
        temperature: Double,
        maxTokens: Int,
        seed: UInt32,
        withReply reply: @escaping (String?, Int64, Int, String?) -> Void
    ) {
        let config = LocalLLMGenerationConfig(
            temperature: temperature,
            maxTokens: maxTokens,
            seed: seed
        )
        let clientProxy = connection?.remoteObjectProxy as? LocalLLMWorkerClientProtocol

        let task = Task.detached(priority: .userInitiated) {
            defer {
                self.lock.withLock {
                    _ = self.activeGenerations.removeValue(forKey: requestID)
                }
            }
            let startedAt = DispatchTime.now().uptimeNanoseconds
            let tokenCounter = TokenCounter()
            do {
                let output = try await self.engine.generate(
                    prompt: prompt,
                    config: config
                ) { piece in
                    tokenCounter.increment()
                    clientProxy?.receiveTokenPiece(piece, requestID: requestID)
                }
                let decodeMs = Int64((DispatchTime.now().uptimeNanoseconds &- startedAt) / 1_000_000)
                let tokenCount = tokenCounter.value
                self.lock.withLock {
                    self.lastDecodeMilliseconds = max(0, decodeMs)
                    self.lastGeneratedTokens = tokenCount
                }
                reply(output, max(0, decodeMs), tokenCount, nil)
            } catch {
                let decodeMs = Int64((DispatchTime.now().uptimeNanoseconds &- startedAt) / 1_000_000)
                reply(nil, max(0, decodeMs), tokenCounter.value, LocalLLMWorkerErrorCode.wireCode(for: error))
            }
        }

        lock.withLock {
            activeGenerations[requestID] = task
        }
    }

    public func cancelGeneration(requestID: String, withReply reply: @escaping () -> Void) {
        let task: Task<Void, Never>? = lock.withLock {
            activeGenerations.removeValue(forKey: requestID)
        }
        task?.cancel()
        reply()
    }

    public func unloadModel(withReply reply: @escaping (Int64) -> Void) {
        let tasksToCancel: [Task<Void, Never>] = lock.withLock {
            let tasks = Array(activeGenerations.values)
            activeGenerations.removeAll()
            return tasks
        }
        for task in tasksToCancel {
            task.cancel()
        }
        Task.detached(priority: .userInitiated) {
            await self.engine.unloadModel()
            let snapshot = await self.currentSnapshot()
            reply(snapshot.rssBytes)
        }
    }

    public func resourceSnapshot(
        withReply reply: @escaping (Int32, Int64, Int64, Int64, Int64, Int, Bool, Int, String?) -> Void
    ) {
        Task.detached(priority: .utility) {
            let snapshot = await self.currentSnapshot()
            reply(
                snapshot.pid,
                snapshot.rssBytes,
                snapshot.peakRSSBytes,
                Int64(snapshot.lastLoadMilliseconds),
                Int64(snapshot.lastDecodeMilliseconds),
                snapshot.lastGeneratedTokens,
                snapshot.isLoaded,
                snapshot.contextSize,
                snapshot.loadedModelPath
            )
        }
    }

    // MARK: - Helpers

    private func currentSnapshot() async -> LocalLLMResourceSnapshot {
        if let engineSnapshot = await engine.resourceSnapshot() {
            return engineSnapshot
        }
        let isLoaded = await engine.isLoaded()
        let contextSize = await engine.contextSize()
        let loadedPath = await engine.loadedModelPath()
        let (loadMs, decodeMs, tokens) = lock.withLock {
            (lastLoadMilliseconds, lastDecodeMilliseconds, lastGeneratedTokens)
        }
        return LocalLLMResourceSnapshot.currentProcess(
            isLoaded: isLoaded,
            contextSize: contextSize,
            loadedModelPath: loadedPath,
            lastLoadMilliseconds: Int(clamping: loadMs),
            lastDecodeMilliseconds: Int(clamping: decodeMs),
            lastGeneratedTokens: tokens
        )
    }

    private static func isValidSHA256Hex(_ hex: String) -> Bool {
        guard hex.count == 64 else { return false }
        return hex.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 48 && scalar.value <= 57)
                || (scalar.value >= 97 && scalar.value <= 102)
        }
    }

    /// Enforces that the worker only loads regular, exact-size, SHA-256 verified GGUF files.
    public static func verifyGGUFFile(
        at fileURL: URL,
        expectedByteCount: Int64,
        expectedSHA256: String
    ) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        guard let fileType = attrs[.type] as? FileAttributeType,
              fileType == .typeRegular,
              let size = attrs[.size] as? NSNumber,
              size.int64Value == expectedByteCount else {
            throw LocalLLMRuntimeError.invalidModelFile
        }

        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }

        var hasher = SHA256()
        var totalBytes: Int64 = 0
        while true {
            try Task.checkCancellation()
            let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            totalBytes += Int64(chunk.count)
            if totalBytes > expectedByteCount {
                throw LocalLLMRuntimeError.invalidModelFile
            }
            hasher.update(data: chunk)
        }

        guard totalBytes == expectedByteCount else {
            throw LocalLLMRuntimeError.invalidModelFile
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        guard digest.caseInsensitiveCompare(expectedSHA256) == .orderedSame else {
            throw LocalLLMRuntimeError.invalidModelFile
        }
    }
}

private final class TokenCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.withLock { count }
    }

    func increment() {
        lock.withLock { count += 1 }
    }
}
