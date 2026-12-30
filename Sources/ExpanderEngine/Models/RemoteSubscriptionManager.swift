import Foundation

/// Result of a conditional HTTPS fetch for a remote snippet subscription.
public enum RemoteSubscriptionFetchResponse: Equatable, Sendable {
    case notModified(etag: String?, lastModified: String?)
    case downloaded(
        data: Data,
        contentType: String?,
        etag: String?,
        lastModified: String?,
        finalURL: URL
    )
}

/// Injectable network transport for `RemoteSubscriptionManager`.
public protocol RemoteSubscriptionTransport: Sendable {
    func fetch(
        url: URL,
        etag: String?,
        lastModified: String?,
        maxBytes: Int
    ) async throws -> RemoteSubscriptionFetchResponse
}

/// Ephemeral `URLSession` transport for remote HTTPS subscriptions.
///
/// Privacy & safety: uses an explicit `.ephemeral` session with no cookie, credential,
/// or disk cache storage, a static version-free `User-Agent`, HTTPS-only redirect
/// validation, and streaming byte-limit enforcement.
public final class URLSessionRemoteSubscriptionTransport: RemoteSubscriptionTransport, @unchecked Sendable {
    public static let userAgent = "DevType"

    private let session: URLSession

    public init(
        timeoutForRequest: TimeInterval = 15,
        timeoutForResource: TimeInterval = 60
    ) {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = timeoutForRequest
        config.timeoutIntervalForResource = timeoutForResource
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func fetch(
        url: URL,
        etag: String?,
        lastModified: String?,
        maxBytes: Int
    ) async throws -> RemoteSubscriptionFetchResponse {
        switch RemoteSubscriptionURLValidator.validate(url.absoluteString) {
        case .success:
            break
        case .failure(let error):
            throw error
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if let etag, !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        if let lastModified, !lastModified.isEmpty {
            request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }

        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = BoundedDownloadDelegate(
                    initialURL: url,
                    maxBytes: maxBytes,
                    continuation: continuation
                )
                task.delegate = delegate
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    private final class BoundedDownloadDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private let maxBytes: Int
        private var currentURL: URL
        private var continuation: CheckedContinuation<RemoteSubscriptionFetchResponse, Error>?
        private var statusCode: Int = 0
        private var contentType: String?
        private var etag: String?
        private var lastModified: String?
        private var buffer = Data()
        private var terminalError: RemoteSubscriptionError?

        init(
            initialURL: URL,
            maxBytes: Int,
            continuation: CheckedContinuation<RemoteSubscriptionFetchResponse, Error>
        ) {
            self.currentURL = initialURL
            self.maxBytes = maxBytes
            self.continuation = continuation
        }

        private func finish(with result: Result<RemoteSubscriptionFetchResponse, Error>) {
            lock.lock()
            let cont = continuation
            continuation = nil
            lock.unlock()
            guard let cont else { return }
            switch result {
            case .success(let value):
                cont.resume(returning: value)
            case .failure(let error):
                cont.resume(throwing: error)
            }
        }

        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let targetURL = request.url,
                  case .success(let validated) = RemoteSubscriptionURLValidator.validate(targetURL.absoluteString) else {
                lock.lock()
                terminalError = .unsafeRedirect
                lock.unlock()
                task.cancel()
                completionHandler(nil)
                return
            }
            lock.lock()
            currentURL = validated
            lock.unlock()
            var sanitized = request
            sanitized.url = validated
            sanitized.setValue(URLSessionRemoteSubscriptionTransport.userAgent, forHTTPHeaderField: "User-Agent")
            completionHandler(sanitized)
        }

        func urlSession(
            _ session: URLSession,
            dataTask: URLSessionDataTask,
            didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                lock.lock()
                terminalError = .networkFailure("Non-HTTP response")
                lock.unlock()
                completionHandler(.cancel)
                return
            }

            let responseETag = http.value(forHTTPHeaderField: "ETag")
            let responseLastModified = http.value(forHTTPHeaderField: "Last-Modified")
            let responseContentType = http.value(forHTTPHeaderField: "Content-Type")

            if http.statusCode == 304 {
                lock.lock()
                statusCode = 304
                etag = responseETag
                lastModified = responseLastModified
                lock.unlock()
                completionHandler(.cancel)
                finish(with: .success(.notModified(etag: responseETag, lastModified: responseLastModified)))
                return
            }

            guard (200..<300).contains(http.statusCode) else {
                lock.lock()
                terminalError = .httpError(statusCode: http.statusCode)
                lock.unlock()
                completionHandler(.cancel)
                return
            }

            if response.expectedContentLength > Int64(maxBytes) {
                lock.lock()
                terminalError = .downloadTooLarge(maxBytes: maxBytes)
                lock.unlock()
                completionHandler(.cancel)
                return
            }

            lock.lock()
            statusCode = http.statusCode
            contentType = responseContentType
            etag = responseETag
            lastModified = responseLastModified
            if let finalURL = http.url {
                currentURL = finalURL
            }
            lock.unlock()
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            lock.lock()
            if buffer.count + data.count > maxBytes {
                terminalError = .downloadTooLarge(maxBytes: maxBytes)
                lock.unlock()
                dataTask.cancel()
                return
            }
            buffer.append(data)
            lock.unlock()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            lock.lock()
            let recordedError = terminalError
            let code = statusCode
            let data = buffer
            let respContentType = contentType
            let respETag = etag
            let respLastModified = lastModified
            let finalURL = currentURL
            lock.unlock()

            if let recordedError {
                finish(with: .failure(recordedError))
                return
            }

            if let error {
                if code == 304 {
                    finish(with: .success(.notModified(etag: respETag, lastModified: respLastModified)))
                    return
                }
                if (error as NSError).code == NSURLErrorCancelled && Task.isCancelled {
                    finish(with: .failure(CancellationError()))
                    return
                }
                finish(with: .failure(RemoteSubscriptionError.networkFailure(error.localizedDescription)))
                return
            }

            if code == 304 {
                finish(with: .success(.notModified(etag: respETag, lastModified: respLastModified)))
                return
            }

            finish(with: .success(.downloaded(
                data: data,
                contentType: respContentType,
                etag: respETag,
                lastModified: respLastModified,
                finalURL: finalURL
            )))
        }
    }
}

/// Snapshot of one remote subscription for Preferences UI display.
public struct RemoteSubscriptionState: Equatable, Identifiable, Sendable {
    public var id: UUID { record.id }
    public let record: RemoteSubscriptionRecord
    public let hasCachedSnapshot: Bool
    public let isRefreshing: Bool
    public let groupCount: Int
    public let snippetCount: Int

    public init(
        record: RemoteSubscriptionRecord,
        hasCachedSnapshot: Bool,
        isRefreshing: Bool,
        groupCount: Int,
        snippetCount: Int
    ) {
        self.record = record
        self.hasCachedSnapshot = hasCachedSnapshot
        self.isRefreshing = isRefreshing
        self.groupCount = groupCount
        self.snippetCount = snippetCount
    }
}

/// Outcome of refreshing a single remote subscription.
public enum RemoteSubscriptionRefreshOutcome: Equatable, Sendable {
    case updated(RemoteSubscriptionRecord)
    case notModified(RemoteSubscriptionRecord)
    case failed(RemoteSubscriptionRecord, RemoteSubscriptionError)
}

/// Manages read-only remote HTTPS snippet subscriptions completely separately from local folder mounts.
///
/// Downloads are staged in a temporary directory, normalized through DevType's existing multi-format
/// importers under `SnippetImporter.ResourceLimits.production`, stripped of secrets and external
/// image/rich-text paths, and atomically written to
/// `SupportDirectory.devType/RemoteSubscriptions/<id>/snapshot.json` only after full validation.
public final class RemoteSubscriptionManager {
    public static let shared = RemoteSubscriptionManager()

    public static let defaultMaxDownloadBytes = SnippetImporter.SnippetImportLimits.maxSourceFileBytes
    /// Delay before an already overdue refresh runs, so launch and wake stay quiet and the
    /// network has a moment to come up.
    static let defaultOverdueRefreshDelay: TimeInterval = 30
    /// Longest wait before retrying a scheduled refresh that failed (for example, offline at wake).
    static let failedRefreshRetryInterval: TimeInterval = 3_600
    private static let snapshotFileName = "snapshot.json"
    private static let stagingDirectoryName = "staging"

    private let lock = NSLock()
    public let registry: RemoteSubscriptionRegistry
    private let subscriptionsRoot: URL
    private let transport: RemoteSubscriptionTransport
    private let maxDownloadBytes: Int
    private let resourceLimits: SnippetImporter.ResourceLimits
    private let schedulerEnabled: Bool
    private let overdueRefreshDelay: TimeInterval
    private let schedulerQueue = DispatchQueue(label: "devtype.remoteSubscriptions.scheduler", qos: .utility)

    private var cachedGroupsByID: [UUID: [SnippetGroup]] = [:]
    private var refreshingIDs: Set<UUID> = []
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private var scheduledTimers: [UUID: DispatchSourceTimer] = [:]
    private var changeListeners: [UUID: () -> Void] = [:]

    public convenience init(
        registry: RemoteSubscriptionRegistry = .shared,
        subscriptionsRoot: URL = SupportDirectory.remoteSubscriptions,
        transport: RemoteSubscriptionTransport = URLSessionRemoteSubscriptionTransport(),
        maxDownloadBytes: Int = RemoteSubscriptionManager.defaultMaxDownloadBytes,
        resourceLimits: SnippetImporter.ResourceLimits = .production,
        startScheduler: Bool = true
    ) {
        self.init(
            registry: registry,
            subscriptionsRoot: subscriptionsRoot,
            transport: transport,
            maxDownloadBytes: maxDownloadBytes,
            resourceLimits: resourceLimits,
            startScheduler: startScheduler,
            overdueRefreshDelay: Self.defaultOverdueRefreshDelay
        )
    }

    init(
        registry: RemoteSubscriptionRegistry,
        subscriptionsRoot: URL,
        transport: RemoteSubscriptionTransport,
        maxDownloadBytes: Int,
        resourceLimits: SnippetImporter.ResourceLimits,
        startScheduler: Bool,
        overdueRefreshDelay: TimeInterval
    ) {
        self.registry = registry
        self.subscriptionsRoot = subscriptionsRoot
        self.transport = transport
        self.maxDownloadBytes = maxDownloadBytes
        self.resourceLimits = resourceLimits
        self.schedulerEnabled = startScheduler
        self.overdueRefreshDelay = overdueRefreshDelay
        bootstrapFromRegistry()
    }

    deinit {
        lock.lock()
        let tasks = Array(activeTasks.values)
        let timers = Array(scheduledTimers.values)
        activeTasks.removeAll()
        scheduledTimers.removeAll()
        lock.unlock()
        for task in tasks {
            task.cancel()
        }
        for timer in timers {
            timer.cancel()
        }
    }

    // MARK: - Listeners

    @discardableResult
    public func addChangeListener(_ listener: @escaping () -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        changeListeners[token] = listener
        lock.unlock()
        return token
    }

    public func removeChangeListener(token: UUID) {
        lock.lock()
        changeListeners.removeValue(forKey: token)
        lock.unlock()
    }

    private func notifyChangeListeners() {
        lock.lock()
        let callbacks = Array(changeListeners.values)
        lock.unlock()
        for callback in callbacks {
            callback()
        }
    }

    // MARK: - Directory Layout

    public func subscriptionDirectory(for id: UUID) -> URL {
        subscriptionsRoot.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    public func snapshotFileURL(for id: UUID) -> URL {
        subscriptionDirectory(for: id).appendingPathComponent(Self.snapshotFileName)
    }

    private func stagingRootURL(for id: UUID) -> URL {
        subscriptionDirectory(for: id).appendingPathComponent(Self.stagingDirectoryName, isDirectory: true)
    }

    // MARK: - Bootstrap & Scheduling

    private func bootstrapFromRegistry() {
        let records = registry.records()
        for record in records {
            if let loaded = loadSnapshotGroups(for: record.id) {
                lock.lock()
                cachedGroupsByID[record.id] = loaded
                lock.unlock()
            }
            rescheduleTimer(for: record)
        }
    }

    /// Seconds until `record` is next due, measured from its persisted `lastAttemptAt` so the
    /// schedule survives relaunch. Returns `nil` when it never refreshes automatically.
    static func nextRefreshDelay(
        for record: RemoteSubscriptionRecord,
        now: Date = Date(),
        overdueDelay: TimeInterval = defaultOverdueRefreshDelay
    ) -> TimeInterval? {
        guard record.isEnabled, let interval = record.refreshInterval.timeInterval else {
            return nil
        }
        guard let lastAttemptAt = record.lastAttemptAt else {
            return overdueDelay
        }
        var wait = interval
        if case .failed = record.syncStatus {
            wait = min(interval, failedRefreshRetryInterval)
        }
        let remaining = lastAttemptAt.addingTimeInterval(wait).timeIntervalSince(now)
        // The upper bound covers a system clock that was moved backwards.
        return min(max(remaining, overdueDelay), wait)
    }

    private func rescheduleTimer(for record: RemoteSubscriptionRecord) {
        guard schedulerEnabled,
              let delay = Self.nextRefreshDelay(for: record, overdueDelay: overdueRefreshDelay) else {
            cancelTimer(for: record.id)
            return
        }
        // One shot on the wall clock, which also advances while the Mac sleeps. `refresh(id:)`
        // schedules the next one.
        let timer = DispatchSource.makeTimerSource(queue: schedulerQueue)
        let leeway = DispatchTimeInterval.milliseconds(Int(min(60, delay / 10) * 1_000))
        timer.schedule(wallDeadline: .now() + delay, leeway: leeway)
        let subscriptionID = record.id
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.triggerBackgroundRefresh(id: subscriptionID)
        }
        lock.lock()
        let previous = scheduledTimers.updateValue(timer, forKey: record.id)
        lock.unlock()
        previous?.cancel()
        timer.resume()
    }

    /// Schedules the next automatic refresh after an attempt. Uses the attempt's own timestamp and
    /// status, so a registry that could not be saved does not make the subscription look overdue.
    private func rescheduleTimer(after outcome: RemoteSubscriptionRefreshOutcome, id: UUID) {
        guard var current = registry.record(id: id) else { return }
        switch outcome {
        case .updated(let attempted), .notModified(let attempted), .failed(let attempted, _):
            current.lastAttemptAt = attempted.lastAttemptAt
            current.syncStatus = attempted.syncStatus
        }
        rescheduleTimer(for: current)
    }

    private func cancelTimer(for id: UUID) {
        lock.lock()
        let timer = scheduledTimers.removeValue(forKey: id)
        lock.unlock()
        timer?.cancel()
    }

    private func triggerBackgroundRefresh(id: UUID) {
        // The timer can fire just after the subscription was disabled, removed, or made manual.
        guard let record = registry.record(id: id),
              record.isEnabled,
              record.refreshInterval.timeInterval != nil else {
            return
        }
        lock.lock()
        if refreshingIDs.contains(id) {
            lock.unlock()
            return
        }
        lock.unlock()

        let task = Task { [weak self] in
            guard let self else { return }
            _ = await self.refresh(id: id)
            self.clearActiveTask(for: id)
        }
        lock.lock()
        activeTasks[id] = task
        lock.unlock()
    }

    private func clearActiveTask(for id: UUID) {
        lock.lock()
        activeTasks.removeValue(forKey: id)
        lock.unlock()
    }

    // MARK: - Subscribe, Refresh, & Lifecycle

    /// Subscribes to a remote HTTPS snippet set, downloading and normalizing it before activating.
    ///
    /// If the URL is already registered, re-enables it, updates the optional display name and
    /// refresh interval, and performs a fresh conditional refresh.
    @discardableResult
    public func subscribe(
        urlString: String,
        displayName: String? = nil,
        refreshInterval: RemoteSubscriptionRefreshInterval = .daily
    ) async throws -> RemoteSubscriptionRecord {
        let validatedURL: URL
        switch RemoteSubscriptionURLValidator.validate(urlString) {
        case .success(let url):
            validatedURL = url
        case .failure(let error):
            throw error
        }

        if var existing = registry.record(forURL: validatedURL) {
            let trimmedName = displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !trimmedName.isEmpty {
                existing.displayName = trimmedName
            }
            existing.refreshInterval = refreshInterval
            existing.isEnabled = true
            try registry.update(existing)
            rescheduleTimer(for: existing)
            let outcome = await refresh(id: existing.id)
            switch outcome {
            case .updated(let updated), .notModified(let updated):
                return updated
            case .failed(_, let error):
                throw error
            }
        }

        let id = UUID()
        let response: RemoteSubscriptionFetchResponse
        do {
            response = try await transport.fetch(
                url: validatedURL,
                etag: nil,
                lastModified: nil,
                maxBytes: maxDownloadBytes
            )
        } catch let error as RemoteSubscriptionError {
            cleanupSubscriptionDirectory(for: id)
            throw error
        } catch {
            cleanupSubscriptionDirectory(for: id)
            throw RemoteSubscriptionError.networkFailure(error.localizedDescription)
        }

        let downloadedData: Data
        let contentType: String?
        let etag: String?
        let lastModified: String?
        let finalURL: URL
        switch response {
        case .downloaded(let data, let respContentType, let respETag, let respLastModified, let respFinalURL):
            downloadedData = data
            contentType = respContentType
            etag = respETag
            lastModified = respLastModified
            finalURL = respFinalURL
        case .notModified:
            cleanupSubscriptionDirectory(for: id)
            throw RemoteSubscriptionError.malformedPayload("Unexpected 304 Not Modified on initial fetch")
        }

        let normalized: NormalizedPayload
        do {
            normalized = try stageAndNormalize(
                data: downloadedData,
                subscriptionID: id,
                sourceURL: finalURL,
                contentType: contentType
            )
            try writeAtomicSnapshot(groups: normalized.groups, for: id)
        } catch let error as RemoteSubscriptionError {
            cleanupSubscriptionDirectory(for: id)
            throw error
        } catch {
            cleanupSubscriptionDirectory(for: id)
            throw RemoteSubscriptionError.malformedPayload(error.localizedDescription)
        }

        let now = Date()
        let record = RemoteSubscriptionRecord(
            id: id,
            urlString: validatedURL.absoluteString,
            displayName: displayName,
            sourceKind: normalized.sourceKind,
            etag: etag,
            lastModified: lastModified,
            refreshInterval: refreshInterval,
            isEnabled: true,
            syncStatus: .synced,
            lastAttemptAt: now,
            lastSyncedAt: now,
            lastError: nil
        )

        do {
            let (stored, inserted) = try registry.add(record)
            guard inserted else {
                // Another subscribe to the same URL finished first; keep only its record.
                cleanupSubscriptionDirectory(for: id)
                return stored
            }
        } catch {
            cleanupSubscriptionDirectory(for: id)
            throw error
        }

        lock.lock()
        cachedGroupsByID[id] = normalized.groups
        lock.unlock()

        rescheduleTimer(for: record)
        notifyChangeListeners()
        DevTypeLog.store.info("Remote subscription added: format=\(normalized.sourceKind.rawValue, privacy: .public) groups=\(normalized.groups.count, privacy: .public)")
        return record
    }

    /// Refreshes a single subscription using conditional HTTP headers (`If-None-Match` / `If-Modified-Since`).
    ///
    /// The headers are only sent while a readable snapshot is cached, so a lost or corrupt one is
    /// downloaded again. On `304 Not Modified`, skips re-parsing and preserves the active snapshot.
    /// On download or validation failure, discards the staged download, preserves the active
    /// snapshot, records the error in the registry, and notifies listeners.
    @discardableResult
    public func refresh(id: UUID) async -> RemoteSubscriptionRefreshOutcome {
        let outcome = await performRefresh(id: id)
        rescheduleTimer(after: outcome, id: id)
        return outcome
    }

    private func performRefresh(id: UUID) async -> RemoteSubscriptionRefreshOutcome {
        guard var record = registry.record(id: id) else {
            let placeholder = RemoteSubscriptionRecord(id: id, urlString: "")
            return .failed(placeholder, .subscriptionNotFound)
        }

        let validatedURL: URL
        switch RemoteSubscriptionURLValidator.validate(record.urlString) {
        case .success(let url):
            validatedURL = url
        case .failure(let error):
            return recordRefreshFailure(record: record, error: error)
        }

        setRefreshing(true, for: id)
        defer { setRefreshing(false, for: id) }

        let hasReadableSnapshot = loadSnapshotGroups(for: id)?.isEmpty == false
        let response: RemoteSubscriptionFetchResponse
        do {
            response = try await transport.fetch(
                url: validatedURL,
                etag: hasReadableSnapshot ? record.etag : nil,
                lastModified: hasReadableSnapshot ? record.lastModified : nil,
                maxBytes: maxDownloadBytes
            )
        } catch let error as RemoteSubscriptionError {
            return recordRefreshFailure(record: record, error: error)
        } catch {
            return recordRefreshFailure(record: record, error: .networkFailure(error.localizedDescription))
        }

        // Guard against unsubscribe racing with an in-flight network request.
        guard let latestRecord = registry.record(id: id) else {
            return .failed(record, .subscriptionNotFound)
        }
        record = latestRecord

        let now = Date()
        switch response {
        case .notModified(let newETag, let newLastModified):
            guard hasReadableSnapshot else {
                return recordRefreshFailure(
                    record: record,
                    error: .malformedPayload("Unexpected 304 Not Modified without a cached snapshot")
                )
            }
            if let newETag, !newETag.isEmpty {
                record.etag = newETag
            }
            if let newLastModified, !newLastModified.isEmpty {
                record.lastModified = newLastModified
            }
            record.lastAttemptAt = now
            record.syncStatus = .notModified
            record.lastError = nil
            try? registry.update(record)
            notifyChangeListeners()
            return .notModified(record)

        case .downloaded(let data, let contentType, let newETag, let newLastModified, let finalURL):
            do {
                let normalized = try stageAndNormalize(
                    data: data,
                    subscriptionID: id,
                    sourceURL: finalURL,
                    contentType: contentType
                )
                try writeAtomicSnapshot(groups: normalized.groups, for: id)

                // Re-check that the subscription was not removed while staging.
                guard var current = registry.record(id: id) else {
                    cleanupSubscriptionDirectory(for: id)
                    return .failed(record, .subscriptionNotFound)
                }
                current.sourceKind = normalized.sourceKind
                // Validators must describe this download, so older ones are never kept.
                current.etag = newETag
                current.lastModified = newLastModified
                current.lastAttemptAt = now
                current.lastSyncedAt = now
                current.syncStatus = .synced
                current.lastError = nil
                try? registry.update(current)

                lock.lock()
                cachedGroupsByID[id] = normalized.groups
                lock.unlock()

                notifyChangeListeners()
                return .updated(current)
            } catch let error as RemoteSubscriptionError {
                return recordRefreshFailure(record: record, error: error)
            } catch {
                return recordRefreshFailure(record: record, error: .malformedPayload(error.localizedDescription))
            }
        }
    }

    /// Refreshes all currently enabled subscriptions sequentially.
    public func refreshAllEnabled() async {
        let enabledIDs = registry.records().filter(\.isEnabled).map(\.id)
        for id in enabledIDs {
            _ = await refresh(id: id)
        }
    }

    /// Enables or disables a subscription without deleting its cached snapshot.
    public func setEnabled(_ enabled: Bool, for id: UUID) throws {
        guard var record = registry.record(id: id) else { return }
        guard record.isEnabled != enabled else { return }
        record.isEnabled = enabled
        try registry.update(record)
        rescheduleTimer(for: record)
        notifyChangeListeners()
    }

    /// Updates a subscription's periodic refresh interval and reschedules its timer.
    public func setRefreshInterval(_ interval: RemoteSubscriptionRefreshInterval, for id: UUID) throws {
        guard var record = registry.record(id: id) else { return }
        guard record.refreshInterval != interval else { return }
        record.refreshInterval = interval
        try registry.update(record)
        rescheduleTimer(for: record)
        notifyChangeListeners()
    }

    /// Unsubscribes: cancels scheduled and in-flight refreshes, removes the registry record,
    /// deletes the subscription's cache and staging directories, and notifies listeners.
    public func unsubscribe(id: UUID) throws {
        cancelTimer(for: id)
        lock.lock()
        let activeTask = activeTasks.removeValue(forKey: id)
        refreshingIDs.remove(id)
        cachedGroupsByID.removeValue(forKey: id)
        lock.unlock()
        activeTask?.cancel()

        _ = try registry.remove(id: id)
        cleanupSubscriptionDirectory(for: id)
        notifyChangeListeners()
    }

    // MARK: - Projection & State

    /// Returns all groups from enabled remote subscriptions tagged with read-only `MountOrigin`
    /// metadata and defensively stripped of secrets.
    public func subscribedGroups() -> [SnippetGroup] {
        let records = registry.records()
        var merged: [SnippetGroup] = []
        for record in records where record.isEnabled {
            let rawGroups = cachedOrDiskGroups(for: record.id)
            guard !rawGroups.isEmpty else { continue }
            let sanitized = SnippetStore.stripSecrets(from: rawGroups)
            let origin = SnippetGroup.MountOrigin(
                mountID: record.id,
                isReadOnly: true,
                mountDisplayName: record.displayName,
                imagesDirectory: nil,
                richTextDirectory: nil
            )
            merged.append(contentsOf: LibraryMountCoordinator.tagGroups(sanitized, origin: origin))
        }
        return merged
    }

    /// Returns UI state snapshots for all registered remote subscriptions.
    public func subscriptionStates() -> [RemoteSubscriptionState] {
        let records = registry.records()
        lock.lock()
        let currentRefreshing = refreshingIDs
        lock.unlock()

        return records.map { record in
            let groups = cachedOrDiskGroups(for: record.id)
            let snippetCount = groups.reduce(0) { $0 + $1.snippets.count }
            let hasSnapshot = FileManager.default.fileExists(atPath: snapshotFileURL(for: record.id).path)
            return RemoteSubscriptionState(
                record: record,
                hasCachedSnapshot: hasSnapshot,
                isRefreshing: currentRefreshing.contains(record.id),
                groupCount: groups.count,
                snippetCount: snippetCount
            )
        }
    }

    /// Returns the display name if `id` belongs to a registered remote subscription.
    public func subscriptionDisplayName(for id: UUID) -> String? {
        registry.record(id: id)?.displayName
    }

    // MARK: - Staging, Normalization, & Atomic Snapshot Swap

    private struct NormalizedPayload {
        let sourceKind: RemoteSubscriptionSourceKind
        let groups: [SnippetGroup]
    }

    private func stageAndNormalize(
        data: Data,
        subscriptionID: UUID,
        sourceURL: URL,
        contentType: String?
    ) throws -> NormalizedPayload {
        guard !data.isEmpty else {
            throw RemoteSubscriptionError.emptyPack
        }
        guard data.count <= maxDownloadBytes else {
            throw RemoteSubscriptionError.downloadTooLarge(maxBytes: maxDownloadBytes)
        }

        let fm = FileManager.default
        let stagingDir = stagingRootURL(for: subscriptionID)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer {
            try? fm.removeItem(at: stagingDir)
            cleanupEmptyStagingRoot(for: subscriptionID)
        }

        let safeFileName = safeStagedFileName(for: sourceURL, contentType: contentType, data: data)
        let stagedFileURL = stagingDir.appendingPathComponent(safeFileName)
        try data.write(to: stagedFileURL, options: .atomic)

        let scratchImagesDir = stagingDir.appendingPathComponent("scratch-images", isDirectory: true)
        let scratchRichTextDir = stagingDir.appendingPathComponent("scratch-richtext", isDirectory: true)
        let scratchImageStore = ImageAttachmentStore(directory: scratchImagesDir)
        let scratchRichTextStore = RichTextDocumentStore(directory: scratchRichTextDir)

        let (detectedKind, rawGroups): (RemoteSubscriptionSourceKind, [SnippetGroup])
        do {
            if isZipPayload(data: data, url: sourceURL, contentType: contentType) {
                (detectedKind, rawGroups) = try normalizeZipPayload(
                    data: data,
                    stagedFileURL: stagedFileURL,
                    stagingDir: stagingDir,
                    imageStore: scratchImageStore,
                    richTextStore: scratchRichTextStore
                )
            } else {
                (detectedKind, rawGroups) = try normalizeSingleFilePayload(
                    data: data,
                    stagedFileURL: stagedFileURL,
                    sourceURL: sourceURL,
                    contentType: contentType,
                    imageStore: scratchImageStore
                )
            }
        } catch let error as RemoteSubscriptionError {
            throw error
        } catch let error as SnippetImporter.ImportError {
            throw mapImportError(error)
        } catch let error as EspansoImporter.ImportError {
            throw RemoteSubscriptionError.malformedPayload(error.localizedDescription)
        } catch {
            throw RemoteSubscriptionError.malformedPayload(error.localizedDescription)
        }

        let sanitizedGroups = sanitizeNormalizedGroups(rawGroups)
        guard !sanitizedGroups.isEmpty else {
            throw RemoteSubscriptionError.emptyPack
        }
        return NormalizedPayload(sourceKind: detectedKind, groups: sanitizedGroups)
    }

    private func normalizeZipPayload(
        data: Data,
        stagedFileURL: URL,
        stagingDir: URL,
        imageStore: ImageAttachmentStore,
        richTextStore: RichTextDocumentStore
    ) throws -> (RemoteSubscriptionSourceKind, [SnippetGroup]) {
        let inspectBudget = SnippetImporter.ResourceBudget(limits: resourceLimits)
        let entries = try InMemoryZipReader.readEntries(
            from: data,
            sourcePath: stagedFileURL.path,
            budget: inspectBudget
        )

        let meaningfulEntries = entries.filter { !isIgnoredArchiveEntry($0.name) }
        guard !meaningfulEntries.isEmpty else {
            throw RemoteSubscriptionError.emptyPack
        }

        if meaningfulEntries.contains(where: { isDevTypeLibraryManifest($0.name) }) {
            let archiveBudget = SnippetImporter.ResourceBudget(limits: resourceLimits)
            let result = try DevTypeArchiveImporter.importArchive(
                stagedFileURL,
                imageStore: imageStore,
                richTextStore: richTextStore,
                budget: archiveBudget,
                stageAttachments: true
            )
            return (.devTypeArchive, result.groups)
        }

        let yamlEntries = meaningfulEntries.filter {
            let ext = ($0.name as NSString).pathExtension.lowercased()
            return ext == "yml" || ext == "yaml"
        }
        if !yamlEntries.isEmpty {
            let extractedDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)
            try extractSafeEntries(meaningfulEntries, into: extractedDir)
            let espansoBudget = SnippetImporter.ResourceBudget(limits: resourceLimits)
            let result = try EspansoImporter.importFrom(
                extractedDir,
                imageStore: imageStore,
                budget: espansoBudget,
                stageAttachments: true
            )
            return (.espanso, result.groups)
        }

        if let jsonEntry = meaningfulEntries.first(where: {
            ($0.name as NSString).pathExtension.lowercased() == "json"
        }) {
            let extractedDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)
            try extractSafeEntries([jsonEntry], into: extractedDir)
            let jsonFile = extractedDir.appendingPathComponent(jsonEntry.name)
            let jsonBudget = SnippetImporter.ResourceBudget(limits: resourceLimits)
            let result = try DevTypeJSONImporter.importFile(jsonFile, budget: jsonBudget)
            return (.devTypeJSON, result.groups)
        }

        if let csvEntry = meaningfulEntries.first(where: {
            ($0.name as NSString).pathExtension.lowercased() == "csv"
        }) {
            let extractedDir = stagingDir.appendingPathComponent("extracted", isDirectory: true)
            try extractSafeEntries([csvEntry], into: extractedDir)
            let csvFile = extractedDir.appendingPathComponent(csvEntry.name)
            let csvBudget = SnippetImporter.ResourceBudget(limits: resourceLimits)
            let result = try CSVImporter.importFile(csvFile, budget: csvBudget)
            return (.csv, result.groups)
        }

        throw RemoteSubscriptionError.unsupportedFormat
    }

    private func normalizeSingleFilePayload(
        data: Data,
        stagedFileURL: URL,
        sourceURL: URL,
        contentType: String?,
        imageStore: ImageAttachmentStore
    ) throws -> (RemoteSubscriptionSourceKind, [SnippetGroup]) {
        let ext = sourceURL.pathExtension.lowercased()
        let normalizedContentType = contentType?.lowercased() ?? ""

        if ext == "json"
            || normalizedContentType.contains("json")
            || looksLikeJSON(data) {
            let budget = SnippetImporter.ResourceBudget(limits: resourceLimits)
            let result = try DevTypeJSONImporter.importFile(stagedFileURL, budget: budget)
            return (.devTypeJSON, result.groups)
        }

        if ext == "yml"
            || ext == "yaml"
            || normalizedContentType.contains("yaml")
            || looksLikeEspansoYAML(data) {
            let yamlURL: URL
            if stagedFileURL.pathExtension.lowercased() == "yml" || stagedFileURL.pathExtension.lowercased() == "yaml" {
                yamlURL = stagedFileURL
            } else {
                yamlURL = stagedFileURL.deletingLastPathComponent().appendingPathComponent("pack.yml")
                try data.write(to: yamlURL, options: .atomic)
            }
            let budget = SnippetImporter.ResourceBudget(limits: resourceLimits)
            let result = try EspansoImporter.importFrom(
                yamlURL,
                imageStore: imageStore,
                budget: budget,
                stageAttachments: true
            )
            return (.espanso, result.groups)
        }

        if ext == "csv" || normalizedContentType.contains("text/csv") {
            let budget = SnippetImporter.ResourceBudget(limits: resourceLimits)
            let result = try CSVImporter.importFile(stagedFileURL, budget: budget)
            return (.csv, result.groups)
        }

        // Fallback detection for extensionless HTTPS endpoints (e.g. raw gist URLs).
        if let jsonResult = try? DevTypeJSONImporter.importFile(
            stagedFileURL,
            budget: SnippetImporter.ResourceBudget(limits: resourceLimits)
        ), !jsonResult.groups.isEmpty {
            return (.devTypeJSON, jsonResult.groups)
        }

        let yamlFallbackURL = stagedFileURL.deletingLastPathComponent().appendingPathComponent("fallback.yml")
        try? data.write(to: yamlFallbackURL, options: .atomic)
        if let espansoResult = try? EspansoImporter.importFrom(
            yamlFallbackURL,
            imageStore: imageStore,
            budget: SnippetImporter.ResourceBudget(limits: resourceLimits),
            stageAttachments: true
        ), !espansoResult.groups.isEmpty {
            return (.espanso, espansoResult.groups)
        }

        if let csvResult = try? CSVImporter.importFile(
            stagedFileURL,
            budget: SnippetImporter.ResourceBudget(limits: resourceLimits)
        ), !csvResult.groups.isEmpty {
            return (.csv, csvResult.groups)
        }

        throw RemoteSubscriptionError.unsupportedFormat
    }

    private func extractSafeEntries(_ entries: [InMemoryZipReader.Entry], into root: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let standardizedRoot = root.standardizedFileURL.path
        let rootPrefix = standardizedRoot.hasSuffix("/") ? standardizedRoot : standardizedRoot + "/"

        for entry in entries {
            let destination = root.appendingPathComponent(entry.name).standardizedFileURL
            guard destination.path.hasPrefix(rootPrefix) else {
                throw RemoteSubscriptionError.unsafeArchiveEntry
            }
            try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try entry.data.write(to: destination, options: .atomic)
        }
    }

    /// Strips secrets, external image paths, rich-text paths, and transient mount origins so
    /// remote subscriptions remain pure, safe, read-only snippet snapshots.
    private func sanitizeNormalizedGroups(_ groups: [SnippetGroup]) -> [SnippetGroup] {
        let secretFree = SnippetStore.stripSecrets(from: groups)
        var sanitizedGroups: [SnippetGroup] = []
        for var group in secretFree {
            group.mountOrigin = nil
            var keptSnippets: [SnippetModel] = []
            for var snippet in group.snippets {
                if snippet.isSecret { continue }
                let trimmedTrigger = snippet.triggerKeyword.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmedTrigger.isEmpty { continue }
                if SnippetImporter.SnippetImportLimits.isOversized(
                    trigger: snippet.triggerKeyword,
                    replacement: snippet.replacementText
                ) {
                    continue
                }
                snippet.mountOrigin = nil
                snippet.imagePath = ""
                snippet.rtfdPath = ""
                if snippet.contentFormat == .rtfd {
                    snippet.contentFormat = nil
                }
                if snippet.replacementText.isEmpty {
                    continue
                }
                keptSnippets.append(snippet)
            }
            if !keptSnippets.isEmpty {
                group.snippets = keptSnippets
                sanitizedGroups.append(group)
            }
        }
        return sanitizedGroups
    }

    private func writeAtomicSnapshot(groups: [SnippetGroup], for id: UUID) throws {
        let document = SnippetDocument(groups: groups, secrets: [])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let encoded = try encoder.encode(document)

        // Verify the normalized JSON round-trips cleanly before swapping the active snapshot.
        let verified = try SnippetStore.decodeDocument(from: encoded)
        guard !verified.groups.isEmpty else {
            throw RemoteSubscriptionError.emptyPack
        }

        let dir = subscriptionDirectory(for: id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let snapshotURL = snapshotFileURL(for: id)
        try encoded.write(to: snapshotURL, options: .atomic)
    }

    private func loadSnapshotGroups(for id: UUID) -> [SnippetGroup]? {
        let url = snapshotFileURL(for: id)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              !data.isEmpty,
              let document = try? SnippetStore.decodeDocument(from: data) else {
            return nil
        }
        return SnippetStore.stripSecrets(from: document.groups)
    }

    private func cachedOrDiskGroups(for id: UUID) -> [SnippetGroup] {
        lock.lock()
        let cached = cachedGroupsByID[id]
        lock.unlock()
        if let cached {
            return cached
        }
        if let loaded = loadSnapshotGroups(for: id) {
            lock.lock()
            cachedGroupsByID[id] = loaded
            lock.unlock()
            return loaded
        }
        return []
    }

    // MARK: - Helpers

    private func recordRefreshFailure(
        record: RemoteSubscriptionRecord,
        error: RemoteSubscriptionError
    ) -> RemoteSubscriptionRefreshOutcome {
        let message = error.localizedDescription
        var updated = registry.record(id: record.id) ?? record
        updated.lastAttemptAt = Date()
        updated.syncStatus = .failed(message)
        updated.lastError = message
        try? registry.update(updated)
        notifyChangeListeners()
        DevTypeLog.store.warning("Remote subscription refresh failed: \(DevTypeLog.errorMetadata(error), privacy: .public)")
        return .failed(updated, error)
    }

    private func setRefreshing(_ refreshing: Bool, for id: UUID) {
        lock.lock()
        if refreshing {
            refreshingIDs.insert(id)
        } else {
            refreshingIDs.remove(id)
        }
        lock.unlock()
        notifyChangeListeners()
    }

    private func cleanupSubscriptionDirectory(for id: UUID) {
        let dir = subscriptionDirectory(for: id)
        try? FileManager.default.removeItem(at: dir)
    }

    private func cleanupEmptyStagingRoot(for id: UUID) {
        let root = stagingRootURL(for: id)
        if let contents = try? FileManager.default.contentsOfDirectory(atPath: root.path),
           contents.isEmpty {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func mapImportError(_ error: SnippetImporter.ImportError) -> RemoteSubscriptionError {
        switch error {
        case .resourceLimitExceeded(let limit):
            return .resourceLimitExceeded(limit)
        case .unsafeArchiveEntry:
            return .unsafeArchiveEntry
        case .malformedSource(let detail):
            return .malformedPayload(detail)
        default:
            return .malformedPayload(error.localizedDescription)
        }
    }

    private func isZipPayload(data: Data, url: URL, contentType: String?) -> Bool {
        if data.count >= 4,
           data[data.startIndex] == 0x50,
           data[data.startIndex + 1] == 0x4B,
           data[data.startIndex + 2] == 0x03,
           data[data.startIndex + 3] == 0x04 {
            return true
        }
        let ext = url.pathExtension.lowercased()
        if ext == "zip" || ext == "devtypelib" {
            return true
        }
        let ct = contentType?.lowercased() ?? ""
        return ct.contains("application/zip") || ct.contains("application/x-zip")
    }

    private func looksLikeJSON(_ data: Data) -> Bool {
        for byte in data {
            if byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                continue
            }
            return byte == 0x7B || byte == 0x5B // '{' or '['
        }
        return false
    }

    private func looksLikeEspansoYAML(_ data: Data) -> Bool {
        guard let prefix = String(data: data.prefix(4_096), encoding: .utf8) else {
            return false
        }
        return prefix.contains("matches:")
    }

    private func isIgnoredArchiveEntry(_ name: String) -> Bool {
        name.hasPrefix("__MACOSX/")
            || name.contains("/__MACOSX/")
            || (name as NSString).lastPathComponent.hasPrefix("._")
            || (name as NSString).lastPathComponent == ".DS_Store"
    }

    private func isDevTypeLibraryManifest(_ name: String) -> Bool {
        let components = name.split(separator: "/")
        guard let last = components.last, last.lowercased() == "library.json" else {
            return false
        }
        return components.count == 1 || components.count == 2
    }

    private func safeStagedFileName(for url: URL, contentType: String?, data: Data) -> String {
        let rawExt = url.pathExtension.lowercased()
        let allowedExtensions: Set<String> = ["json", "yml", "yaml", "csv", "zip", "devtypelib"]
        if allowedExtensions.contains(rawExt) {
            return "payload.\(rawExt)"
        }
        if isZipPayload(data: data, url: url, contentType: contentType) {
            return "payload.zip"
        }
        if looksLikeJSON(data) {
            return "payload.json"
        }
        if looksLikeEspansoYAML(data) {
            return "payload.yml"
        }
        return "payload.dat"
    }
}
