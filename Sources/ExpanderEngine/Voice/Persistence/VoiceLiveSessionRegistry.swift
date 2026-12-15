import Foundation

/// Session IDs the coordinator is still running (capture, recognition, delivery). Their
/// directories already exist on disk — a manifest and a `capture.caf` still being written —
/// so the History browser and retention must leave them alone until the session ends.
public final class VoiceLiveSessionRegistry: @unchecked Sendable {
    public static let shared = VoiceLiveSessionRegistry()

    private let lock = NSLock()
    private var live: Set<VoiceSessionID> = []

    public init() {}

    public func begin(_ id: VoiceSessionID) {
        lock.lock()
        live.insert(id)
        lock.unlock()
    }

    public func end(_ id: VoiceSessionID) {
        lock.lock()
        live.remove(id)
        lock.unlock()
    }

    public func isLive(_ id: VoiceSessionID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return live.contains(id)
    }
}
