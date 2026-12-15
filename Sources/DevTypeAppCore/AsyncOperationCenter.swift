import AppKit
import ExpanderEngine

/// Categories of long-running asynchronous work coordinated across DevType.
enum AsyncOperationKind: String, Hashable, Sendable, CaseIterable {
    case aiTransform
    case whisperModelDownload
    case appleSpeechInstall
    case updateCheck
    case updateInstall
    case libraryBackupRestore
    case secretStorageRepair
}

/// Progress mode reported by an active `AsyncOperation`.
enum AsyncOperationProgress: Equatable, Sendable {
    case indeterminate
    case determinate(Double)

    /// Clamps determinate progress to `0...1`; returns `nil` when indeterminate.
    var clampedFraction: Double? {
        switch self {
        case .indeterminate:
            return nil
        case .determinate(let value):
            guard value.isFinite else { return 0 }
            return min(max(value, 0), 1)
        }
    }
}

/// Terminal outcome recorded when an `AsyncOperation` leaves `AsyncOperationCenter`.
enum AsyncOperationTerminalOutcome: Equatable, Sendable {
    /// Operation finished successfully.
    case completed
    /// Operation was cancelled (caller or `AsyncOperationCenter.cancel(id:)` already handled feedback).
    case cancelled
    /// Operation failed (caller is responsible for error toast/alert feedback).
    case failed
}

/// Immutable snapshot of one live asynchronous operation.
struct AsyncOperation: Identifiable, Equatable, Sendable {
    let id: UUID
    let kind: AsyncOperationKind
    var title: String
    var detail: String?
    var progress: AsyncOperationProgress
    let showsInFloatingHUD: Bool
    let isCancellable: Bool
    let blocksPreferencesLocalization: Bool
}

/// Thread-safe observer table so `@MainActor` views/controllers can unregister
/// synchronously from `deinit` without violating Swift concurrency isolation.
private final class AsyncOperationObserverRegistry: @unchecked Sendable {
    typealias Handler = @MainActor ([AsyncOperation]) -> Void

    private let lock = NSLock()
    private var order: [UUID] = []
    private var handlers: [UUID: Handler] = [:]

    func add(_ handler: @escaping Handler) -> UUID {
        let token = UUID()
        lock.lock()
        order.append(token)
        handlers[token] = handler
        lock.unlock()
        return token
    }

    func remove(_ token: UUID) {
        lock.lock()
        handlers.removeValue(forKey: token)
        order.removeAll { $0 == token }
        lock.unlock()
    }

    func snapshot() -> [Handler] {
        lock.lock()
        let current = order.compactMap { handlers[$0] }
        lock.unlock()
        return current
    }
}

/// Shared `@MainActor` coordinator for long-running async operations across DevType.
///
/// Tracks direct AI transforms, Whisper model downloads, Apple Speech asset installs,
/// and manual update checks in one place so Preferences, the menu bar, and the floating
/// HUD stay synchronized and long downloads survive closing Preferences.
@MainActor
final class AsyncOperationCenter {
    static let shared = AsyncOperationCenter()

    private(set) var operations: [AsyncOperation] = []

    private var cancelHandlers: [UUID: @MainActor () -> Void] = [:]
    private var ownedTasks: [UUID: Task<Void, Never>] = [:]
    private var userCancelledIDs: Set<UUID> = []
    private var terminalOutcomes: [UUID: AsyncOperationTerminalOutcome] = [:]
    private var terminalOutcomeOrder: [UUID] = []
    private static let maxRecordedTerminalOutcomes = 128
    private let observers = AsyncOperationObserverRegistry()

    init() {}

    /// Operations that should appear in the floating `ActivityStatusHUDPanel`.
    var foregroundOperations: [AsyncOperation] {
        operations.filter(\.showsInFloatingHUD)
    }

    var hasActiveOperations: Bool {
        !operations.isEmpty
    }

    /// True while any coordinator-owned operation should defer Preferences localization
    /// controller replacement.
    var hasPreferencesLocalizationBlockingOperation: Bool {
        operations.contains(where: \.blocksPreferencesLocalization)
    }

    func operation(ofKind kind: AsyncOperationKind) -> AsyncOperation? {
        operations.first { $0.kind == kind }
    }

    func isRunning(_ kind: AsyncOperationKind) -> Bool {
        operations.contains { $0.kind == kind }
    }

    /// Registers a new async operation.
    ///
    /// When `singleFlight` is `true`, returns `nil` if an operation of the same `kind` is
    /// already active.
    @discardableResult
    func begin(
        id: UUID = UUID(),
        kind: AsyncOperationKind,
        title: String,
        detail: String? = nil,
        progress: AsyncOperationProgress = .indeterminate,
        showsInFloatingHUD: Bool = true,
        blocksPreferencesLocalization: Bool = false,
        singleFlight: Bool = true,
        onCancel: (@MainActor () -> Void)? = nil
    ) -> UUID? {
        if singleFlight, isRunning(kind) {
            return nil
        }

        let normalizedProgress: AsyncOperationProgress
        switch progress {
        case .indeterminate:
            normalizedProgress = .indeterminate
        case .determinate(let value):
            let clamped = value.isFinite ? min(max(value, 0), 1) : 0
            normalizedProgress = .determinate(clamped)
        }

        let operation = AsyncOperation(
            id: id,
            kind: kind,
            title: title,
            detail: detail,
            progress: normalizedProgress,
            showsInFloatingHUD: showsInFloatingHUD,
            isCancellable: onCancel != nil,
            blocksPreferencesLocalization: blocksPreferencesLocalization
        )
        operations.append(operation)
        if let onCancel {
            cancelHandlers[id] = onCancel
        }
        notifyObservers()
        return id
    }

    /// Updates the progress, detail, or title of an active operation.
    func updateProgress(
        id: UUID,
        progress: AsyncOperationProgress,
        detail: String? = nil,
        title: String? = nil
    ) {
        guard let index = operations.firstIndex(where: { $0.id == id }) else { return }
        switch progress {
        case .indeterminate:
            operations[index].progress = .indeterminate
        case .determinate(let value):
            let clamped = value.isFinite ? min(max(value, 0), 1) : 0
            operations[index].progress = .determinate(clamped)
        }
        if let detail {
            operations[index].detail = detail
        }
        if let title {
            operations[index].title = title
        }
        notifyObservers()
    }

    /// Returns the recorded terminal outcome for a finished or cancelled operation, if known.
    func terminalOutcome(for id: UUID) -> AsyncOperationTerminalOutcome? {
        terminalOutcomes[id]
    }

    private func recordTerminalOutcome(_ outcome: AsyncOperationTerminalOutcome, for id: UUID) {
        if terminalOutcomes[id] == nil {
            terminalOutcomeOrder.append(id)
        }
        terminalOutcomes[id] = outcome
        while terminalOutcomeOrder.count > Self.maxRecordedTerminalOutcomes {
            let evicted = terminalOutcomeOrder.removeFirst()
            terminalOutcomes.removeValue(forKey: evicted)
        }
    }

    /// Marks an operation completed (or ended with `outcome`) and clears its cancel handler and owned task.
    func finish(id: UUID, outcome: AsyncOperationTerminalOutcome = .completed) {
        ownedTasks.removeValue(forKey: id)
        cancelHandlers.removeValue(forKey: id)
        let wasUserCancelled = userCancelledIDs.remove(id) != nil
        guard let index = operations.firstIndex(where: { $0.id == id }) else {
            if wasUserCancelled {
                recordTerminalOutcome(.cancelled, for: id)
            }
            return
        }
        operations.remove(at: index)
        recordTerminalOutcome(wasUserCancelled ? .cancelled : outcome, for: id)
        notifyObservers()
    }

    /// Cancels an active operation, invokes its cancel handler, and removes it.
    ///
    /// Returns `true` when an active cancellable operation was cancelled.
    @discardableResult
    func cancel(id: UUID) -> Bool {
        guard let index = operations.firstIndex(where: { $0.id == id }),
              let handler = cancelHandlers.removeValue(forKey: id) else {
            return false
        }
        let operation = operations.remove(at: index)
        userCancelledIDs.insert(id)
        recordTerminalOutcome(.cancelled, for: id)
        let task = ownedTasks.removeValue(forKey: id)
        notifyObservers()
        handler()
        task?.cancel()
        DevTypeAccessibility.announce(
            LocalizationManager.shared.s("activity.ops.cancelled", operation.title)
        )
        return true
    }

    /// Convenience helper to cancel the active operation of a given kind.
    @discardableResult
    func cancel(kind: AsyncOperationKind) -> Bool {
        guard let op = operation(ofKind: kind) else { return false }
        return cancel(id: op.id)
    }

    /// Cancels every active cancellable operation and clears all state.
    func cancelAll() {
        let activeIDs = operations.map(\.id)
        for id in activeIDs where !cancel(id: id) {
            ownedTasks.removeValue(forKey: id)?.cancel()
            finish(id: id, outcome: .cancelled)
        }
    }

    /// Subscribes to operation list updates. When `deliverInitial` is `true`, invokes
    /// `observer` immediately with the current operations so newly attached UI reattaches
    /// to live tasks seamlessly.
    @discardableResult
    func addObserver(
        deliverInitial: Bool = true,
        _ observer: @escaping @MainActor ([AsyncOperation]) -> Void
    ) -> UUID {
        let token = observers.add(observer)
        if deliverInitial {
            observer(operations)
        }
        return token
    }

    /// Safe to call from any `deinit` regardless of actor isolation.
    nonisolated func removeObserver(_ token: UUID) {
        observers.remove(token)
    }

    private func notifyObservers() {
        let snapshot = operations
        for handler in observers.snapshot() {
            handler(snapshot)
        }
    }

    // MARK: - Coordinator-Owned Tasks

    /// Runs a Whisper model download owned by the coordinator so closing Preferences
    /// does not interrupt the download.
    @discardableResult
    func startWhisperModelDownload(
        model: String = WhisperServerSetup.defaultModel,
        controller: WhisperServerController = .shared,
        loc: LocalizationManager = .shared,
        presentFailureAlert: Bool = true,
        alertWindowProvider: @escaping @MainActor () -> NSWindow? = {
            PreferencesWindowController.shared.visibleWindow
        },
        download: (@Sendable (@escaping @Sendable (Double) -> Void) async -> Result<URL, WhisperServerController.DownloadFailure>)? = nil,
        onFinished: (@MainActor (Result<URL, WhisperServerController.DownloadFailure>) -> Void)? = nil
    ) -> UUID? {
        let id = UUID()
        let modelDisplayName = WhisperModelCatalog.descriptor(for: model)?.displayName ?? model
        guard begin(
            id: id,
            kind: .whisperModelDownload,
            title: loc.s("activity.op.whisper.title"),
            detail: loc.s("activity.op.whisper.downloadingModel", modelDisplayName),
            progress: .determinate(0),
            showsInFloatingHUD: false,
            blocksPreferencesLocalization: true,
            singleFlight: true,
            onCancel: { [weak self] in
                self?.ownedTasks[id]?.cancel()
            }
        ) != nil else {
            return nil
        }

        let runner: @Sendable (@escaping @Sendable (Double) -> Void) async -> Result<URL, WhisperServerController.DownloadFailure> =
            download ?? { progress in
                await controller.downloadModel(model, progress: progress)
            }

        let task = Task { @MainActor [weak self] in
            let result = await runner { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let percent = Int((min(max(fraction, 0), 1) * 100).rounded())
                    self.updateProgress(
                        id: id,
                        progress: .determinate(fraction),
                        detail: loc.s("activity.op.whisper.progress", percent)
                    )
                }
            }
            guard let self else { return }
            let wasCancelled = Task.isCancelled || self.userCancelledIDs.contains(id)
            self.finish(id: id)
            if wasCancelled {
                onFinished?(.failure(.cancelled))
                return
            }
            if case .failure(let failure) = result,
               failure != .cancelled,
               presentFailureAlert {
                DevTypeAlert.warn(
                    title: loc.s("prefs.voice.whisper.modelFailed"),
                    message: failure.userMessage,
                    window: alertWindowProvider()
                )
            }
            onFinished?(result)
        }
        ownedTasks[id] = task
        return id
    }

    /// Runs an Apple Speech on-device asset installation owned by the coordinator so
    /// closing Preferences does not interrupt the install.
    @discardableResult
    func startAppleSpeechAssetInstall(
        locale: Locale = .current,
        loc: LocalizationManager = .shared,
        presentFailureAlert: Bool = true,
        alertWindowProvider: @escaping @MainActor () -> NSWindow? = {
            PreferencesWindowController.shared.visibleWindow
        },
        install: (@Sendable () async throws -> Void)? = nil,
        onFinished: (@MainActor (Result<Void, Error>) -> Void)? = nil
    ) -> UUID? {
        let id = UUID()
        guard begin(
            id: id,
            kind: .appleSpeechInstall,
            title: loc.s("activity.op.appleSpeech.title"),
            detail: loc.s("activity.op.appleSpeech.installing"),
            progress: .indeterminate,
            showsInFloatingHUD: false,
            blocksPreferencesLocalization: true,
            singleFlight: true,
            onCancel: { [weak self] in
                self?.ownedTasks[id]?.cancel()
            }
        ) != nil else {
            return nil
        }

        let runner: @Sendable () async throws -> Void = install ?? {
            let adapter = AppleSpeechAnalyzerAdapter(locale: locale)
            _ = try await adapter.installAssets(
                for: locale,
                deadline: Date().addingTimeInterval(15 * 60)
            )
        }

        let task = Task { @MainActor [weak self] in
            do {
                try await runner()
                guard let self else { return }
                let wasCancelled = Task.isCancelled || self.userCancelledIDs.contains(id)
                self.finish(id: id)
                if wasCancelled {
                    onFinished?(.failure(CancellationError()))
                } else {
                    onFinished?(.success(()))
                }
            } catch is CancellationError {
                guard let self else { return }
                let wasCancelledByCaller = Task.isCancelled || self.userCancelledIDs.contains(id)
                self.finish(id: id)
                if !wasCancelledByCaller, presentFailureAlert {
                    DevTypeAlert.warn(
                        title: loc.s("prefs.voice.appleAssets.failed.title"),
                        message: loc.s("prefs.voice.appleAssets.failed.message"),
                        window: alertWindowProvider()
                    )
                }
                onFinished?(.failure(CancellationError()))
            } catch {
                guard let self else { return }
                let wasCancelledByCaller = Task.isCancelled || self.userCancelledIDs.contains(id)
                self.finish(id: id)
                if !wasCancelledByCaller, presentFailureAlert {
                    DevTypeAlert.warn(
                        title: loc.s("prefs.voice.appleAssets.failed.title"),
                        message: loc.s("prefs.voice.appleAssets.failed.message"),
                        window: alertWindowProvider()
                    )
                }
                onFinished?(.failure(error))
            }
        }
        ownedTasks[id] = task
        return id
    }
}
