import AppKit
import Foundation

/// Snapshot of an external application that was most recently activated.
public struct ExternalAppDescriptor: Equatable, Sendable {
    public let bundleIdentifier: String
    public let localizedName: String

    public init(bundleIdentifier: String, localizedName: String) {
        self.bundleIdentifier = bundleIdentifier
        self.localizedName = localizedName
    }
}

/// Thread-safe observer of `NSWorkspace.didActivateApplicationNotification` that remembers the
/// most recently active external application (excluding DevType itself and background-only
/// processes without a bundle identifier).
///
/// Designed to never block the main thread or perform AX IPC: it reads only the notification's
/// `NSRunningApplication` metadata under a short lock.
public final class LastExternalAppTracker {
    public static let shared = LastExternalAppTracker()

    private let lock = NSLock()
    private let notificationCenter: NotificationCenter
    private let ownProcessIdentifier: () -> pid_t
    private let ownBundleIdentifier: () -> String?
    private var latest: ExternalAppDescriptor?
    private var workspaceObserver: NSObjectProtocol?
    private var listeners: [UUID: () -> Void] = [:]

    public init(
        notificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        ownProcessIdentifier: @escaping () -> pid_t = { ProcessInfo.processInfo.processIdentifier },
        ownBundleIdentifier: @escaping () -> String? = { Bundle.main.bundleIdentifier }
    ) {
        self.notificationCenter = notificationCenter
        self.ownProcessIdentifier = ownProcessIdentifier
        self.ownBundleIdentifier = ownBundleIdentifier
    }

    deinit {
        stop()
    }

    /// Most recently observed external application since launch, or `nil` if none has activated yet.
    public var lastExternalApp: ExternalAppDescriptor? {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    /// Begins observing workspace application activations. Idempotent.
    /// Intentionally does not pre-seed from `frontmostApplication` so a cold launch before any
    /// external app switch reports `nil`.
    public func start() {
        lock.lock()
        guard workspaceObserver == nil else {
            lock.unlock()
            return
        }
        workspaceObserver = notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else {
                return
            }
            _ = self.record(application: app)
        }
        lock.unlock()
    }

    /// Stops observing workspace application activations.
    public func stop() {
        lock.lock()
        let observer = workspaceObserver
        workspaceObserver = nil
        lock.unlock()
        if let observer {
            notificationCenter.removeObserver(observer)
        }
    }

    /// Clears the recorded external application (primarily for tests).
    public func reset() {
        lock.lock()
        latest = nil
        let callbacks = Array(listeners.values)
        lock.unlock()
        callbacks.forEach { $0() }
    }

    /// Registers a listener invoked off-lock whenever the recorded external app changes.
    @discardableResult
    public func addObserver(_ handler: @escaping () -> Void) -> UUID {
        let token = UUID()
        lock.lock()
        listeners[token] = handler
        lock.unlock()
        return token
    }

    public func removeObserver(_ token: UUID) {
        lock.lock()
        listeners.removeValue(forKey: token)
        lock.unlock()
    }

    @discardableResult
    public func record(application: NSRunningApplication) -> Bool {
        recordActivation(
            bundleIdentifier: application.bundleIdentifier,
            localizedName: application.localizedName,
            processIdentifier: application.processIdentifier,
            activationPolicy: application.activationPolicy
        )
    }

    /// Validates and records an external application activation. Returns `true` when the
    /// candidate was accepted as the latest external app.
    @discardableResult
    public func recordActivation(
        bundleIdentifier: String?,
        localizedName: String?,
        processIdentifier: pid_t,
        activationPolicy: NSApplication.ActivationPolicy = .regular
    ) -> Bool {
        guard processIdentifier > 0, processIdentifier != ownProcessIdentifier() else {
            return false
        }
        guard activationPolicy != .prohibited else {
            return false
        }
        guard let trimmedBundleID = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmedBundleID.isEmpty else {
            return false
        }
        if let selfID = ownBundleIdentifier()?.trimmingCharacters(in: .whitespacesAndNewlines),
           !selfID.isEmpty,
           trimmedBundleID.caseInsensitiveCompare(selfID) == .orderedSame {
            return false
        }

        let trimmedName = localizedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let displayName = trimmedName.isEmpty ? trimmedBundleID : trimmedName
        let descriptor = ExternalAppDescriptor(
            bundleIdentifier: trimmedBundleID,
            localizedName: displayName
        )

        lock.lock()
        let changed = latest != descriptor
        latest = descriptor
        let callbacks = changed ? Array(listeners.values) : []
        lock.unlock()

        callbacks.forEach { $0() }
        return true
    }
}
