import Darwin
import Foundation

/// POSIX `AF_UNIX` client for the optional local macro provider (`devtype-macrod`).
///
/// Modeled on `LappiClient`:
/// - Strictly local `AF_UNIX` stream sockets only (no network sockets).
/// - `O_NONBLOCK`, `FD_CLOEXEC`, `SO_NOSIGPIPE`.
/// - One shared wall-clock deadline across connect, write, and reply read.
/// - Strict reply byte cap.
/// - Owner-only directory (`0700`) and peer verification (`lstat` `0600` + `LOCAL_PEERCRED` UID match)
///   before writing any request bytes.
/// - Zero in-process `Process` fallback when the socket is unavailable.
public struct MacroProviderClient: Sendable {
    /// Interactive callers default to 500 ms.
    public static let defaultTimeout: TimeInterval = 0.5

    /// Hard upper bound for any single socket exchange (5 s).
    public static let maximumTimeout: TimeInterval = 5.0

    /// Default socket path relative to `$HOME`.
    public static let defaultSocketRelativeToHome = "Library/Caches/devtype/macro.sock"

    public let socketPath: String
    public let timeout: TimeInterval
    public let replyCapBytes: Int
    public let maxOutputBytes: Int

    public init(
        socketPath: String,
        timeout: TimeInterval = MacroProviderClient.defaultTimeout,
        replyCapBytes: Int = MacroProviderWire.defaultReplyCapBytes,
        maxOutputBytes: Int = MacroProviderWire.defaultReplyCapBytes
    ) {
        self.socketPath = socketPath
        self.timeout = timeout
        self.replyCapBytes = min(max(64, replyCapBytes), MacroProviderWire.maxReplyCapBytes)
        self.maxOutputBytes = min(max(1, maxOutputBytes), MacroProviderWire.maxReplyCapBytes)
    }

    /// `DEVTYPE_MACRO_SOCKET` when set and non-empty, else `$HOME/Library/Caches/devtype/macro.sock`.
    public static func defaultSocketPath(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        if let override = environment["DEVTYPE_MACRO_SOCKET"], !override.isEmpty {
            return override
        }
        guard let home = environment["HOME"], !home.isEmpty else { return nil }
        return (home as NSString).appendingPathComponent(defaultSocketRelativeToHome)
    }

    /// Creates a client from current `MacroProviderPreferences`, or returns nil if no socket path can be named.
    public static func configured(
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> MacroProviderClient? {
        guard let path = MacroProviderPreferences.effectiveSocketPath(
            defaults: defaults,
            environment: environment
        ) else {
            return nil
        }
        return MacroProviderClient(
            socketPath: path,
            timeout: MacroProviderPreferences.timeoutInterval(defaults: defaults)
        )
    }

    private static let exchangeQueue = DispatchQueue(
        label: "com.devtype.macroProvider.exchange",
        qos: .utility,
        attributes: .concurrent
    )

    /// Executes a shell or script macro off the calling thread.
    public func execute(kind: MacroProviderKind, payload: String) async -> MacroProviderOutcome {
        await withCheckedContinuation { continuation in
            Self.exchangeQueue.async {
                continuation.resume(returning: executeBlocking(kind: kind, payload: payload))
            }
        }
    }

    /// Blocking execution against the local Unix socket. Call off the main thread.
    public func executeBlocking(kind: MacroProviderKind, payload: String) -> MacroProviderOutcome {
        let request = MacroProviderRequest(kind: kind, payload: payload)
        guard let line = request.encodeLine() else {
            return .unavailable(.overBound)
        }
        switch Self.exchange(
            line: line,
            socketPath: socketPath,
            timeout: timeout,
            replyCap: replyCapBytes
        ) {
        case .success(let reply):
            return MacroProviderReplyParser.parseExecution(reply, maxOutputBytes: maxOutputBytes)
        case .failure(let failure):
            return .unavailable(failure.reason)
        }
    }

    /// Probes the socket connection and verifies owner-only directory and `LOCAL_PEERCRED` ownership.
    public func probeConnection(isEnabled: Bool = true) async -> MacroProviderProbeStatus {
        await withCheckedContinuation { continuation in
            Self.exchangeQueue.async {
                continuation.resume(returning: probeConnectionBlocking(isEnabled: isEnabled))
            }
        }
    }

    /// Blocking connection probe. Call off the main thread.
    public func probeConnectionBlocking(isEnabled: Bool = true) -> MacroProviderProbeStatus {
        guard isEnabled else {
            return MacroProviderProbeStatus(state: .disabled, socketPath: socketPath, latencyMs: nil)
        }
        guard let line = MacroProviderRequest.ping().encodeLine() else {
            return MacroProviderProbeStatus(state: .unavailable(.overBound), socketPath: socketPath, latencyMs: nil)
        }
        let started = DispatchTime.now().uptimeNanoseconds
        let result = Self.exchange(
            line: line,
            socketPath: socketPath,
            timeout: timeout,
            replyCap: replyCapBytes
        )
        let elapsedMs = Int((DispatchTime.now().uptimeNanoseconds &- started) / 1_000_000)
        switch result {
        case .success(let reply):
            if let info = MacroProviderReplyParser.parsePing(reply) {
                return MacroProviderProbeStatus(
                    state: .connected(allowlistActive: info.allowlistActive, ruleCount: info.ruleCount),
                    socketPath: socketPath,
                    latencyMs: elapsedMs
                )
            }
            return MacroProviderProbeStatus(
                state: .unavailable(.replyUnparseable),
                socketPath: socketPath,
                latencyMs: elapsedMs
            )
        case .failure(let failure):
            return MacroProviderProbeStatus(
                state: .unavailable(failure.reason),
                socketPath: socketPath,
                latencyMs: elapsedMs
            )
        }
    }

    // MARK: - POSIX exchange

    struct ExchangeFailure: Error, Equatable {
        let reason: MacroProviderUnavailableReason
    }

    static func exchange(
        line: Data,
        socketPath: String,
        timeout: TimeInterval,
        replyCap: Int
    ) -> Result<Data, ExchangeFailure> {
        guard timeout > 0, timeout.isFinite else {
            return .failure(ExchangeFailure(reason: .deadline))
        }
        let bounded = min(timeout, maximumTimeout)
        let deadline = DispatchTime.now().uptimeNanoseconds &+ UInt64(bounded * 1_000_000_000)

        guard socketPath.hasPrefix("/"), var address = unixAddress(path: socketPath) else {
            DevTypeLog.macroProvider.error("[MacroProvider] invalid or non-absolute socket path")
            return .failure(ExchangeFailure(reason: .invalidSocketPath))
        }

        // Verify owner-only (0700) parent directory permissions before opening a connection.
        if let dirFailure = verifyParentDirectory(socketPath: socketPath) {
            return .failure(dirFailure)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            logErrno("socket()", errno)
            return .failure(ExchangeFailure(reason: .connectRefused))
        }
        defer { close(fd) }

        var one: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            logErrno("setsockopt(SO_NOSIGPIPE)", errno)
            return .failure(ExchangeFailure(reason: .connectRefused))
        }
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0,
              fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
            logErrno("fcntl(O_NONBLOCK)", errno)
            return .failure(ExchangeFailure(reason: .connectRefused))
        }

        if let failure = connect(fd: fd, address: &address, deadline: deadline) {
            return .failure(failure)
        }

        // Verify socket mode (0600), socket owner, and LOCAL_PEERCRED UID before sending any bytes.
        if let peerFailure = verifyPeer(fd: fd, socketPath: socketPath) {
            return .failure(peerFailure)
        }

        var framed = line
        framed.append(0x0A)
        let writeFailure = writeAll(fd: fd, bytes: framed, deadline: deadline)
        let readResult = readLine(fd: fd, cap: replyCap, deadline: deadline)
        if let writeFailure, case .failure = readResult {
            return .failure(writeFailure)
        }
        return readResult
    }

    static func unixAddress(path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard !bytes.isEmpty, bytes.count < capacity, !bytes.contains(0) else { return nil }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
        }
        return address
    }

    /// Pure verifier for owner-only (`0700`) socket parent directory permissions.
    static func directoryIsOwnerOnly(stMode: mode_t?, ownerUID: uid_t?, ownUID: uid_t) -> Bool {
        guard let stMode, let ownerUID else { return false }
        guard stMode & S_IFMT == S_IFDIR else { return false }
        guard (stMode & 0o7777) == 0o700 else { return false }
        return ownerUID == ownUID
    }

    /// Pure verifier for socket file mode (`0600`), socket owner UID, and `LOCAL_PEERCRED` peer UID.
    static func peerIsAuthorized(
        socketMode: mode_t?,
        socketUID: uid_t?,
        peerCredVersion: UInt32?,
        peerUID: uid_t?,
        ownUID: uid_t
    ) -> Bool {
        guard let socketMode, let socketUID, let peerCredVersion, let peerUID else { return false }
        guard socketMode & S_IFMT == S_IFSOCK else { return false }
        guard (socketMode & 0o7777) == 0o600 else { return false }
        guard socketUID == ownUID else { return false }
        guard peerCredVersion == UInt32(XUCRED_VERSION) else { return false }
        return peerUID == ownUID
    }

    private static func verifyParentDirectory(socketPath: String) -> ExchangeFailure? {
        let parentDir = (socketPath as NSString).deletingLastPathComponent
        guard !parentDir.isEmpty else {
            return ExchangeFailure(reason: .invalidSocketPath)
        }
        var info = stat()
        guard lstat(parentDir, &info) == 0 else {
            let code = errno
            if code == ENOENT || code == ENOTDIR {
                return ExchangeFailure(reason: .socketNotFound)
            }
            logErrno("lstat(parentDir)", code)
            return ExchangeFailure(reason: .insecureDirectory)
        }
        guard directoryIsOwnerOnly(stMode: info.st_mode, ownerUID: info.st_uid, ownUID: getuid()) else {
            DevTypeLog.macroProvider.error("[MacroProvider] socket parent directory failed 0700 owner-only check")
            return ExchangeFailure(reason: .insecureDirectory)
        }
        return nil
    }

    private static func verifyPeer(fd: Int32, socketPath: String) -> ExchangeFailure? {
        var info = stat()
        let listed = lstat(socketPath, &info)
        let listErrno = errno

        var cred = xucred()
        var credLen = socklen_t(MemoryLayout<xucred>.size)
        let peered = getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &credLen)
        let peerErrno = errno

        let socketMode: mode_t? = listed == 0 ? info.st_mode : nil
        let socketUID: uid_t? = listed == 0 ? info.st_uid : nil
        let peerVersion: UInt32? = (peered == 0 && credLen == socklen_t(MemoryLayout<xucred>.size))
            ? cred.cr_version
            : nil
        let peerUID: uid_t? = (peered == 0 && credLen == socklen_t(MemoryLayout<xucred>.size))
            ? cred.cr_uid
            : nil

        guard peerIsAuthorized(
            socketMode: socketMode,
            socketUID: socketUID,
            peerCredVersion: peerVersion,
            peerUID: peerUID,
            ownUID: getuid()
        ) else {
            if listed != 0 { logErrno("lstat(socket)", listErrno) }
            if peered != 0 { logErrno("getsockopt(LOCAL_PEERCRED)", peerErrno) }
            DevTypeLog.macroProvider.error("[MacroProvider] peer refused before write (LOCAL_PEERCRED / mode mismatch)")
            return ExchangeFailure(reason: .peerUnauthorized)
        }
        return nil
    }

    private static func remainingMilliseconds(_ deadline: UInt64) -> Int32? {
        let now = DispatchTime.now().uptimeNanoseconds
        guard now < deadline else { return nil }
        let left = (deadline - now + 999_999) / 1_000_000
        return Int32(clamping: max(1, left))
    }

    private static func wait(fd: Int32, events: Int16, deadline: UInt64) -> Result<Int16, ExchangeFailure> {
        while true {
            guard let ms = remainingMilliseconds(deadline) else {
                return .failure(ExchangeFailure(reason: .deadline))
            }
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let ready = poll(&descriptor, 1, ms)
            if ready > 0 { return .success(descriptor.revents) }
            if ready == 0 { continue }
            let code = errno
            if code == EINTR || code == EAGAIN { continue }
            logErrno("poll()", code)
            return .failure(ExchangeFailure(reason: .closedWithoutReply))
        }
    }

    private static func connect(fd: Int32, address: inout sockaddr_un, deadline: UInt64) -> ExchangeFailure? {
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) }
        }
        if result == 0 { return nil }
        let code = errno
        guard code == EINPROGRESS || code == EINTR else { return connectFailure(code) }
        switch wait(fd: fd, events: Int16(POLLOUT), deadline: deadline) {
        case .failure(let failure):
            return failure
        case .success:
            var soError: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &size) == 0 else {
                logErrno("getsockopt(SO_ERROR)", errno)
                return ExchangeFailure(reason: .connectRefused)
            }
            return soError == 0 ? nil : connectFailure(soError)
        }
    }

    private static func connectFailure(_ code: Int32) -> ExchangeFailure {
        switch code {
        case ENOENT, ENOTDIR:
            return ExchangeFailure(reason: .socketNotFound)
        case ECONNREFUSED, EACCES, EPERM, EPROTOTYPE, ENOTSOCK, EAGAIN:
            return ExchangeFailure(reason: .connectRefused)
        default:
            logErrno("connect()", code)
            return ExchangeFailure(reason: .connectRefused)
        }
    }

    private static func writeAll(fd: Int32, bytes: Data, deadline: UInt64) -> ExchangeFailure? {
        var offset = 0
        while offset < bytes.count {
            switch wait(fd: fd, events: Int16(POLLOUT), deadline: deadline) {
            case .failure(let failure):
                return failure
            case .success(let revents):
                if revents & Int16(POLLOUT) == 0, revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 {
                    return ExchangeFailure(reason: .closedWithoutReply)
                }
            }
            let written = bytes.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
            }
            if written > 0 {
                offset += written
                continue
            }
            let code = errno
            if written < 0, code == EINTR || code == EAGAIN { continue }
            return ExchangeFailure(reason: .closedWithoutReply)
        }
        return nil
    }

    private static func readLine(fd: Int32, cap: Int, deadline: UInt64) -> Result<Data, ExchangeFailure> {
        var buffer = Data()
        let chunkSize = 16 * 1_024
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        while true {
            if case .failure(let failure) = wait(fd: fd, events: Int16(POLLIN), deadline: deadline) {
                return .failure(failure)
            }
            let want = min(chunkSize, cap + 1 - buffer.count)
            let count = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(fd, base, want)
            }
            if count == 0 {
                return .failure(ExchangeFailure(reason: .closedWithoutReply))
            }
            if count < 0 {
                let code = errno
                if code == EINTR || code == EAGAIN { continue }
                return .failure(ExchangeFailure(reason: .closedWithoutReply))
            }
            let fresh = chunk[0..<count]
            if let newline = fresh.firstIndex(of: 0x0A) {
                buffer.append(contentsOf: fresh[0..<newline])
                guard buffer.count <= cap else {
                    return .failure(ExchangeFailure(reason: .replyOverCap))
                }
                guard !buffer.isEmpty else {
                    return .failure(ExchangeFailure(reason: .closedWithoutReply))
                }
                return .success(buffer)
            }
            buffer.append(contentsOf: fresh)
            if buffer.count > cap {
                return .failure(ExchangeFailure(reason: .replyOverCap))
            }
        }
    }

    private static func logErrno(_ call: String, _ code: Int32) {
        DevTypeLog.macroProvider.error("[MacroProvider] \(call, privacy: .public) failed errno=\(code, privacy: .public)")
    }
}
