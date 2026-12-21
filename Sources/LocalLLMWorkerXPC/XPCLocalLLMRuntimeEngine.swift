import Foundation
import LocalLLMRuntime

/// `LocalLLMRuntimeEngine` adapter that isolates all `libllama.dylib` and GGUF weight
/// allocations inside the `com.devtype.llm-worker` XPC service process.
///
/// Terminating the worker via `terminateWorker()` invalidates the `NSXPCConnection` so
/// `launchd` exits the worker process immediately and macOS reclaims 100% of worker RSS.
public final class XPCLocalLLMRuntimeEngine: LocalLLMRuntimeEngine, @unchecked Sendable {
    private enum ConnectionMode: Sendable {
        case serviceName(String)
        case endpointProvider(@Sendable () -> NSXPCListenerEndpoint)
    }

    /// Longest a finished generation waits for token callbacks still in flight.
    private static let tokenDrainTimeout: TimeInterval = 1.0

    private let mode: ConnectionMode
    private let lock = NSLock()
    private let tokenRouter = TokenStreamRouter()
    private var connection: NSXPCConnection?
    private var loaded = false
    private var currentPath: String?
    private var currentContextSize = 0
    private var lastLaunchLatencyMs: Int?
    private var pendingColdLaunchStartNs: UInt64?

    public init(serviceName: String = LocalLLMWorkerXPCConstants.serviceName) {
        self.mode = .serviceName(serviceName)
    }

    /// Injectable initializer for hermetic unit tests and `DEVTYPE_BENCH=1` benchmarks
    /// using an in-process anonymous `NSXPCListener`.
    public init(endpointProvider: @escaping @Sendable () -> NSXPCListenerEndpoint) {
        self.mode = .endpointProvider(endpointProvider)
    }

    deinit {
        let existing: NSXPCConnection? = lock.withLock {
            let conn = connection
            connection = nil
            return conn
        }
        existing?.invalidate()
    }

    public func isLibraryAvailable() -> Bool {
        true
    }

    public func isLoaded() async -> Bool {
        lock.withLock { loaded && connection != nil }
    }

    public func loadedModelPath() async -> String? {
        lock.withLock { loaded ? currentPath : nil }
    }

    public func contextSize() async -> Int {
        lock.withLock { loaded ? currentContextSize : 0 }
    }

    public func lastWorkerLaunchLatencyMilliseconds() async -> Int? {
        lock.withLock { lastLaunchLatencyMs }
    }

    public func loadModel(at path: URL, contextSize: Int) async throws {
        throw LocalLLMRuntimeError.invalidModelFile
    }

    public func loadModel(
        at path: URL,
        contextSize: Int,
        expectedByteCount: Int64?,
        expectedSHA256: String?
    ) async throws {
        try Task.checkCancellation()
        guard let expectedByteCount, expectedByteCount > 0,
              let expectedSHA256, !expectedSHA256.isEmpty else {
            throw LocalLLMRuntimeError.invalidModelFile
        }

        let (conn, coldStartNs) = ensureConnection()
        let standardizedPath = path.standardizedFileURL.path

        let resolvedContext: Int = try await withCheckedThrowingContinuation { continuation in
            let guardOnce = ContinuationOnce<Result<Int, Error>> { result in
                continuation.resume(with: result)
            }
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ _ in
                self.markConnectionDropped(conn)
                guardOnce.finish(.failure(LocalLLMRuntimeError.loadFailed))
            }) as? LocalLLMWorkerServiceProtocol else {
                guardOnce.finish(.failure(LocalLLMRuntimeError.loadFailed))
                return
            }

            proxy.loadModel(
                atPath: standardizedPath,
                expectedByteCount: expectedByteCount,
                expectedSHA256: expectedSHA256,
                contextSize: contextSize
            ) { statusCode, ctxSize, _, errorCode in
                if let coldStartNs {
                    let launchMs = Int((DispatchTime.now().uptimeNanoseconds &- coldStartNs) / 1_000_000)
                    self.lock.withLock {
                        self.lastLaunchLatencyMs = max(0, launchMs)
                        self.pendingColdLaunchStartNs = nil
                    }
                }
                if statusCode == 0, errorCode == nil {
                    self.lock.withLock {
                        self.loaded = true
                        self.currentPath = standardizedPath
                        self.currentContextSize = ctxSize > 0 ? ctxSize : contextSize
                    }
                    guardOnce.finish(.success(ctxSize > 0 ? ctxSize : contextSize))
                } else {
                    let mapped = LocalLLMWorkerErrorCode.runtimeError(
                        from: errorCode ?? LocalLLMWorkerErrorCode.loadFailed
                    )
                    guardOnce.finish(.failure(mapped))
                }
            }
        }

        _ = resolvedContext
    }

    public func unloadModel() async {
        _ = await terminateWorker()
    }

    public func terminateWorker() async -> LocalLLMWorkerEvictionMetrics? {
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let existing: NSXPCConnection? = lock.withLock { connection }
        guard let existing else {
            lock.withLock {
                loaded = false
                currentPath = nil
                currentContextSize = 0
                pendingColdLaunchStartNs = nil
            }
            return nil
        }

        let beforeSnapshot = await fetchResourceSnapshot(on: existing)
        await requestRemoteUnload(on: existing)

        lock.withLock {
            if connection === existing {
                connection = nil
            }
            loaded = false
            currentPath = nil
            currentContextSize = 0
            pendingColdLaunchStartNs = nil
        }
        tokenRouter.removeAll()
        // Invalidate the XPC connection so launchd terminates the worker process
        // and macOS reclaims 100% of model and KV-cache pages.
        existing.invalidate()

        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds &- startedAt) / 1_000_000)
        let beforeRSS = beforeSnapshot?.rssBytes ?? 0
        return LocalLLMWorkerEvictionMetrics(
            workerPID: beforeSnapshot?.pid,
            rssBeforeBytes: beforeRSS,
            reclaimedBytes: beforeRSS,
            elapsedMilliseconds: max(0, elapsedMs)
        )
    }

    public func resourceSnapshot() async -> LocalLLMResourceSnapshot? {
        let existing: NSXPCConnection? = lock.withLock { connection }
        guard let existing else { return nil }
        return await fetchResourceSnapshot(on: existing)
    }

    public func generate(
        prompt: String,
        config: LocalLLMGenerationConfig,
        onToken: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        try Task.checkCancellation()
        let existing: NSXPCConnection? = lock.withLock { loaded ? connection : nil }
        guard let conn = existing else {
            throw LocalLLMRuntimeError.notLoaded
        }

        let requestID = UUID().uuidString
        tokenRouter.register(requestID: requestID, handler: onToken)
        defer {
            tokenRouter.unregister(requestID: requestID)
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let guardOnce = ContinuationOnce<Result<String, Error>> { result in
                    continuation.resume(with: result)
                }
                guard let proxy = conn.remoteObjectProxyWithErrorHandler({ _ in
                    self.markConnectionDropped(conn)
                    guardOnce.finish(.failure(LocalLLMRuntimeError.generationFailed))
                }) as? LocalLLMWorkerServiceProtocol else {
                    guardOnce.finish(.failure(LocalLLMRuntimeError.generationFailed))
                    return
                }

                proxy.generate(
                    requestID: requestID,
                    prompt: prompt,
                    temperature: config.temperature,
                    maxTokens: config.maxTokens,
                    seed: config.seed
                ) { fullText, _, tokenCount, errorCode in
                    if let errorCode {
                        let mapped = LocalLLMWorkerErrorCode.runtimeError(from: errorCode)
                        if mapped == .cancelled {
                            guardOnce.finish(.failure(CancellationError()))
                        } else {
                            guardOnce.finish(.failure(mapped))
                        }
                        return
                    }
                    guard let fullText else {
                        guardOnce.finish(.failure(LocalLLMRuntimeError.generationFailed))
                        return
                    }
                    // The reply can overtake the token callbacks sent before it. Complete once
                    // they have all been delivered, bounded in case one never arrives.
                    self.tokenRouter.whenDelivered(tokenCount, requestID: requestID) {
                        guardOnce.finish(.success(fullText))
                    }
                    DispatchQueue.global().asyncAfter(deadline: .now() + Self.tokenDrainTimeout) {
                        guardOnce.finish(.success(fullText))
                    }
                }
            }
        } onCancel: {
            if let proxy = conn.remoteObjectProxyWithErrorHandler({ _ in }) as? LocalLLMWorkerServiceProtocol {
                proxy.cancelGeneration(requestID: requestID) {}
            }
        }
    }

    // MARK: - Connection Lifecycle

    private func ensureConnection() -> (NSXPCConnection, UInt64?) {
        lock.withLock {
            if let existing = connection {
                return (existing, nil)
            }
            let startedAt = DispatchTime.now().uptimeNanoseconds
            let conn: NSXPCConnection
            switch mode {
            case .serviceName(let name):
                conn = NSXPCConnection(serviceName: name)
            case .endpointProvider(let provider):
                conn = NSXPCConnection(listenerEndpoint: provider())
            }
            conn.remoteObjectInterface = NSXPCInterface(with: LocalLLMWorkerServiceProtocol.self)
            conn.exportedInterface = NSXPCInterface(with: LocalLLMWorkerClientProtocol.self)
            conn.exportedObject = tokenRouter
            conn.interruptionHandler = { [weak self, weak conn] in
                guard let self, let conn else { return }
                self.markConnectionDropped(conn)
            }
            conn.invalidationHandler = { [weak self, weak conn] in
                guard let self, let conn else { return }
                self.markConnectionDropped(conn)
            }
            conn.resume()
            connection = conn
            pendingColdLaunchStartNs = startedAt
            return (conn, startedAt)
        }
    }

    private func markConnectionDropped(_ dropped: NSXPCConnection) {
        lock.withLock {
            if connection === dropped {
                connection = nil
                loaded = false
                currentPath = nil
                currentContextSize = 0
                pendingColdLaunchStartNs = nil
            }
        }
    }

    private func fetchResourceSnapshot(on conn: NSXPCConnection) async -> LocalLLMResourceSnapshot? {
        await withCheckedContinuation { continuation in
            let guardOnce = ContinuationOnce<LocalLLMResourceSnapshot?> { snapshot in
                continuation.resume(returning: snapshot)
            }
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ _ in
                guardOnce.finish(nil)
            }) as? LocalLLMWorkerServiceProtocol else {
                guardOnce.finish(nil)
                return
            }
            proxy.resourceSnapshot { pid, rssBytes, peakRSSBytes, loadMs, decodeMs, generatedTokens, isLoaded, ctxSize, loadedPath in
                guardOnce.finish(
                    LocalLLMResourceSnapshot(
                        pid: pid,
                        rssBytes: rssBytes,
                        peakRSSBytes: peakRSSBytes,
                        lastLoadMilliseconds: Int(clamping: loadMs),
                        lastDecodeMilliseconds: Int(clamping: decodeMs),
                        lastGeneratedTokens: generatedTokens,
                        isLoaded: isLoaded,
                        contextSize: ctxSize,
                        loadedModelPath: loadedPath
                    )
                )
            }
        }
    }

    private func requestRemoteUnload(on conn: NSXPCConnection) async {
        await withCheckedContinuation { continuation in
            let guardOnce = ContinuationOnce<Void> {
                continuation.resume()
            }
            guard let proxy = conn.remoteObjectProxyWithErrorHandler({ _ in
                guardOnce.finish(())
            }) as? LocalLLMWorkerServiceProtocol else {
                guardOnce.finish(())
                return
            }
            proxy.unloadModel { _ in
                guardOnce.finish(())
            }
        }
    }
}

private final class TokenStreamRouter: NSObject, LocalLLMWorkerClientProtocol, @unchecked Sendable {
    private struct Stream {
        let handler: @Sendable (String) -> Void
        var delivered = 0
        var waiter: (expected: Int, completion: @Sendable () -> Void)?
    }

    private let lock = NSLock()
    private var streams: [String: Stream] = [:]

    func register(requestID: String, handler: @escaping @Sendable (String) -> Void) {
        lock.withLock { streams[requestID] = Stream(handler: handler) }
    }

    func unregister(requestID: String) {
        lock.withLock { _ = streams.removeValue(forKey: requestID) }
    }

    func removeAll() {
        lock.withLock { streams.removeAll() }
    }

    /// Runs `completion` once `expected` pieces of `requestID` have been handled.
    func whenDelivered(_ expected: Int, requestID: String, completion: @escaping @Sendable () -> Void) {
        let ready: Bool = lock.withLock {
            guard let stream = streams[requestID], stream.delivered < expected else { return true }
            streams[requestID]?.waiter = (expected, completion)
            return false
        }
        if ready { completion() }
    }

    func receiveTokenPiece(_ piece: String, requestID: String) {
        let handler = lock.withLock { streams[requestID]?.handler }
        handler?(piece)
        // Counted after the handler returns, so a completed wait means the piece was consumed.
        let completion: (@Sendable () -> Void)? = lock.withLock {
            guard var stream = streams[requestID] else { return nil }
            stream.delivered += 1
            var due: (@Sendable () -> Void)?
            if let waiter = stream.waiter, stream.delivered >= waiter.expected {
                due = waiter.completion
                stream.waiter = nil
            }
            streams[requestID] = stream
            return due
        }
        completion?()
    }
}

private final class ContinuationOnce<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var completed = false
    private let onComplete: @Sendable (Value) -> Void

    init(_ onComplete: @escaping @Sendable (Value) -> Void) {
        self.onComplete = onComplete
    }

    func finish(_ value: Value) {
        let shouldRun: Bool = lock.withLock {
            if completed { return false }
            completed = true
            return true
        }
        if shouldRun {
            onComplete(value)
        }
    }
}
