import Darwin
import Foundation

/// Unix-domain socket server for `devtype-macrod`.
///
/// Creates the socket parent directory with mode `0700`, binds the `AF_UNIX` socket with mode `0600`,
/// and verifies every connecting client via `LOCAL_PEERCRED` (`cr_uid == getuid()`) before reading.
public final class MacroDaemonServer: @unchecked Sendable {
    public static let maxRequestBytes = 65_536

    public let socketPath: String
    public let config: MacroDaemonConfig

    private let stateLock = NSLock()
    private var listenFD: Int32 = -1
    private var isStopped = false

    public init(socketPath: String, config: MacroDaemonConfig) {
        self.socketPath = socketPath
        self.config = config
    }

    deinit {
        stop()
    }

    /// Prepares the owner-only `0700` directory and binds the `0600` `AF_UNIX` listening socket.
    public func bindAndListen() throws {
        let parentDir = (socketPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(
            atPath: parentDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = chmod(parentDir, 0o700)
        _ = unlink(socketPath)

        var address = sockaddr_un()
        let bytes = Array(socketPath.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard !bytes.isEmpty, bytes.count < capacity, !bytes.contains(0) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG))
        }
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        let bound = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }

        guard chmod(socketPath, 0o600) == 0 else {
            let code = errno
            close(fd)
            _ = unlink(socketPath)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }

        guard Darwin.listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            _ = unlink(socketPath)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(code))
        }

        stateLock.lock()
        listenFD = fd
        isStopped = false
        stateLock.unlock()
    }

    /// Runs the accept loop until `stop()` is called.
    public func runLoop() {
        while true {
            stateLock.lock()
            let fd = listenFD
            let stopped = isStopped
            stateLock.unlock()
            if stopped || fd < 0 { break }

            let clientFD = Darwin.accept(fd, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }

            DispatchQueue.global(qos: .userInitiated).async { [config] in
                Self.handleClient(fd: clientFD, config: config)
            }
        }
    }

    public func stop() {
        stateLock.lock()
        let fd = listenFD
        listenFD = -1
        isStopped = true
        stateLock.unlock()
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        _ = unlink(socketPath)
    }

    private static func handleClient(fd: Int32, config: MacroDaemonConfig) {
        defer { close(fd) }

        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))

        // Verify client peer ownership using LOCAL_PEERCRED before reading any request bytes.
        var cred = xucred()
        var credLen = socklen_t(MemoryLayout<xucred>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &credLen) == 0,
              credLen == socklen_t(MemoryLayout<xucred>.size),
              cred.cr_version == UInt32(XUCRED_VERSION),
              cred.cr_uid == getuid() else {
            return
        }

        guard let line = readRequestLine(fd: fd, cap: maxRequestBytes) else {
            writeJSON(fd: fd, object: [
                "schema_version": 1,
                "status": "refused",
                "reason": "invalid_request"
            ])
            return
        }

        let response = processRequestLine(line, config: config)
        writeJSON(fd: fd, object: response)
    }

    /// Pure request dispatcher (also directly unit-testable).
    public static func processRequestLine(_ line: Data, config: MacroDaemonConfig) -> [String: Any] {
        guard let object = try? JSONSerialization.jsonObject(with: line, options: []),
              let dict = object as? [String: Any],
              let schema = dict["schema_version"] as? Int,
              schema == 1,
              let op = dict["op"] as? String else {
            return [
                "schema_version": 1,
                "status": "refused",
                "reason": "invalid_request"
            ]
        }

        if op == "ping" {
            return [
                "schema_version": 1,
                "status": "ok",
                "allowlist_active": true,
                "rule_count": config.allowlist.count
            ]
        }

        guard op == "execute",
              let rawKind = dict["kind"] as? String,
              let kind = DaemonMacroKind(rawValue: rawKind),
              let payload = dict["payload"] as? String else {
            return [
                "schema_version": 1,
                "status": "refused",
                "reason": "invalid_request"
            ]
        }

        switch MacroAllowlistPolicy.evaluate(kind: kind, payload: payload, config: config) {
        case .failure(let refusal):
            return [
                "schema_version": 1,
                "status": "refused",
                "reason": refusal.rawValue
            ]
        case .success(let plan):
            switch MacroCommandRunner.run(plan) {
            case .success(let output, let truncated):
                return [
                    "schema_version": 1,
                    "status": "ok",
                    "output": output,
                    "truncated": truncated
                ]
            case .timedOut:
                return [
                    "schema_version": 1,
                    "status": "error",
                    "message": "command_timed_out"
                ]
            case .failed(let message):
                return [
                    "schema_version": 1,
                    "status": "error",
                    "message": message
                ]
            }
        }
    }

    private static func readRequestLine(fd: Int32, cap: Int) -> Data? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4_096)
        while true {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 2_000)
            if ready <= 0 { return nil }
            let want = min(chunk.count, cap + 1 - buffer.count)
            let count = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(fd, base, want)
            }
            if count <= 0 { return nil }
            let fresh = chunk[0..<count]
            if let nl = fresh.firstIndex(of: 0x0A) {
                buffer.append(contentsOf: fresh[0..<nl])
                return buffer.count <= cap && !buffer.isEmpty ? buffer : nil
            }
            buffer.append(contentsOf: fresh)
            if buffer.count > cap { return nil }
        }
    }

    private static func writeJSON(fd: Int32, object: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return
        }
        data.append(0x0A)
        var offset = 0
        while offset < data.count {
            let written = data.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.write(fd, base.advanced(by: offset), data.count - offset)
            }
            if written <= 0 {
                if written < 0 && errno == EINTR { continue }
                return
            }
            offset += written
        }
    }
}
