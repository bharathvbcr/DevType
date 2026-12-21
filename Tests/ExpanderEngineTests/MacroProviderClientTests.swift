import Darwin
import Foundation
import XCTest
@testable import ExpanderEngine

/// Tests for `MacroProviderClient`, `MacroProviderPreferences`, provider-backed macro tokens
/// (`{{shell:...}}`, `{{script:...}}`, `%shell:...%`, `%script:...%`), literal-output provenance,
/// and fail-closed security guardrails.
final class MacroProviderClientTests: XCTestCase {

    private final class FakeMacroProviderServer {
        let directory: String
        let path: String
        private let listenFD: Int32
        private let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var _receivedRequest = Data()

        var receivedRequest: Data {
            lock.lock()
            defer { lock.unlock() }
            return _receivedRequest
        }

        init(
            tag: String,
            dirMode: mode_t = 0o700,
            socketMode: mode_t = 0o600,
            handler: @escaping (Int32, FakeMacroProviderServer) -> Void
        ) throws {
            let unique = "\(getpid())-\(tag)-\(UUID().uuidString.prefix(8))"
            directory = "/private/tmp/dtm-\(unique)"
            path = directory + "/m.sock"
            try? FileManager.default.removeItem(atPath: directory)
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            XCTAssertEqual(chmod(directory, dirMode), 0)

            listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
            XCTAssertGreaterThanOrEqual(listenFD, 0)
            var address = try XCTUnwrap(MacroProviderClient.unixAddress(path: path))
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            XCTAssertEqual(bound, 0)
            XCTAssertEqual(chmod(path, socketMode), 0)
            XCTAssertEqual(Darwin.listen(listenFD, 4), 0)

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                defer {
                    close(self.listenFD)
                    self.done.signal()
                }
                let clientFD = Darwin.accept(self.listenFD, nil, nil)
                guard clientFD >= 0 else { return }
                defer { close(clientFD) }
                handler(clientFD, self)
            }
        }

        deinit {
            close(listenFD)
            try? FileManager.default.removeItem(atPath: directory)
        }

        func readRequest(_ fd: Int32) {
            var buf = [UInt8](repeating: 0, count: 4096)
            var collected = Data()
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n <= 0 { break }
                collected.append(contentsOf: buf[0..<n])
                if collected.contains(0x0A) { break }
            }
            lock.lock()
            _receivedRequest = collected
            lock.unlock()
        }

        static func write(_ fd: Int32, _ data: Data) {
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var sent = 0
                while sent < data.count {
                    let n = Darwin.write(fd, base.advanced(by: sent), data.count - sent)
                    if n <= 0 { break }
                    sent += n
                }
            }
        }

        @discardableResult
        func waitUntilDone(timeout: TimeInterval = 2.0) -> Bool {
            done.wait(timeout: .now() + timeout) == .success
        }
    }

    // MARK: - Preferences & Guardrails

    func testProviderIsDisabledByDefaultAndRefusesSecretOrSecureInput() {
        let suiteName = "devtype.test.macroProvider.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(MacroProviderPreferences.isEnabled(defaults: defaults))
        XCTAssertEqual(
            MacroProviderPreferences.executionRefusal(
                isEnabled: MacroProviderPreferences.isEnabled(defaults: defaults),
                isSecureInput: false,
                isSecretSnippet: false
            ),
            .disabled
        )

        MacroProviderPreferences.setEnabled(true, defaults: defaults)
        XCTAssertTrue(MacroProviderPreferences.isEnabled(defaults: defaults))

        XCTAssertEqual(
            MacroProviderPreferences.executionRefusal(
                isEnabled: true,
                isSecureInput: false,
                isSecretSnippet: true
            ),
            .secretSnippet
        )
        XCTAssertEqual(
            MacroProviderPreferences.executionRefusal(
                isEnabled: true,
                isSecureInput: true,
                isSecretSnippet: false
            ),
            .secureInput
        )
        XCTAssertNil(
            MacroProviderPreferences.executionRefusal(
                isEnabled: true,
                isSecureInput: false,
                isSecretSnippet: false
            )
        )
    }

    // MARK: - POSIX AF_UNIX Client

    func testRoundTripSuccessOverOwnerOnlySocket() throws {
        let server = try FakeMacroProviderServer(tag: "ok") { fd, srv in
            srv.readRequest(fd)
            let reply = #"{"schema_version":1,"status":"ok","output":"main"}"# + "\n"
            FakeMacroProviderServer.write(fd, Data(reply.utf8))
        }

        let client = MacroProviderClient(socketPath: server.path, timeout: 2.0)
        let outcome = client.executeBlocking(kind: .shell, payload: "git rev-parse --abbrev-ref HEAD")
        XCTAssertEqual(outcome, .output(text: "main", truncated: false))
        XCTAssertTrue(server.waitUntilDone())

        let sentJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: server.receivedRequest) as? [String: Any]
        )
        XCTAssertEqual(sentJSON["kind"] as? String, "shell")
        XCTAssertEqual(sentJSON["payload"] as? String, "git rev-parse --abbrev-ref HEAD")
    }

    func testProbeConnectionVerifiesOwnerUID() throws {
        let server = try FakeMacroProviderServer(tag: "probe") { fd, srv in
            srv.readRequest(fd)
            let reply = #"{"schema_version":1,"status":"ok","allowlist_active":true,"rule_count":2}"# + "\n"
            FakeMacroProviderServer.write(fd, Data(reply.utf8))
        }
        let client = MacroProviderClient(socketPath: server.path, timeout: 2.0)
        let status = client.probeConnectionBlocking(isEnabled: true)
        XCTAssertEqual(status.state, .connected(allowlistActive: true, ruleCount: 2))
        XCTAssertTrue(status.isConnected)
        XCTAssertTrue(server.waitUntilDone())
    }

    func testNon0700ParentDirectoryIsRefusedBeforeConnecting() throws {
        let server = try FakeMacroProviderServer(tag: "bad-dir", dirMode: 0o755) { fd, srv in
            srv.readRequest(fd)
        }
        let client = MacroProviderClient(socketPath: server.path, timeout: 1.0)
        let outcome = client.executeBlocking(kind: .shell, payload: "echo hi")
        XCTAssertEqual(outcome, .unavailable(.insecureDirectory))
        XCTAssertEqual(server.receivedRequest, Data(), "No request bytes may be sent on insecure directory")
    }

    func testNon0600SocketModeIsRefusedBeforeWriting() throws {
        let server = try FakeMacroProviderServer(tag: "bad-sock", dirMode: 0o700, socketMode: 0o666) { fd, srv in
            srv.readRequest(fd)
        }
        let client = MacroProviderClient(socketPath: server.path, timeout: 1.0)
        let outcome = client.executeBlocking(kind: .shell, payload: "echo hi")
        XCTAssertEqual(outcome, .unavailable(.peerUnauthorized))
        XCTAssertEqual(server.receivedRequest, Data(), "No request bytes may be sent to world-writable socket")
    }

    func testHungServerEnforcesWallClockDeadline() throws {
        let release = DispatchSemaphore(value: 0)
        let server = try FakeMacroProviderServer(tag: "hang") { fd, srv in
            srv.readRequest(fd)
            _ = release.wait(timeout: .now() + 2.0)
        }
        defer { release.signal() }

        let started = Date()
        let client = MacroProviderClient(socketPath: server.path, timeout: 0.15)
        let outcome = client.executeBlocking(kind: .shell, payload: "sleep 10")
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(outcome, .unavailable(.deadline))
        XCTAssertLessThan(elapsed, 1.5, "Client must enforce bounded wall-clock deadline")
    }

    func testOversizedReplyIsRejectedWithReplyOverCap() throws {
        let server = try FakeMacroProviderServer(tag: "overcap") { fd, srv in
            srv.readRequest(fd)
            let huge = String(repeating: "A", count: MacroProviderWire.defaultReplyCapBytes + 128)
            let reply = #"{"schema_version":1,"status":"ok","output":""# + huge + "\"}\n"
            FakeMacroProviderServer.write(fd, Data(reply.utf8))
        }
        let client = MacroProviderClient(socketPath: server.path, timeout: 2.0)
        let outcome = client.executeBlocking(kind: .shell, payload: "echo big")
        XCTAssertEqual(outcome, .unavailable(.replyOverCap))
        XCTAssertTrue(server.waitUntilDone())
    }

    // MARK: - Macro Engine Integration & Provenance

    func testProviderMacrosExpandWithLiteralProvenanceAndNeverReparse() {
        var env = MacroEnvironment.default
        env.allowExternalProvider = true
        env.isSecretSnippet = false
        env.providerExecutor = { kind, payload in
            if kind == .shell && payload == "git branch" {
                return .output(text: "feat/{{date}}{{cursor}}%clipboard", truncated: false)
            }
            if kind == .script && payload == "hello.py" {
                return .output(text: "{{upper:should-stay-literal}}", truncated: false)
            }
            return .refused(reason: "not_allowlisted")
        }

        let mustache = MacroRenderer.expand(
            content: "branch: {{shell:git branch}}",
            clipboardText: "",
            environment: env
        )
        XCTAssertNil(mustache.failure)
        XCTAssertEqual(mustache.text, "branch: feat/{{date}}{{cursor}}%clipboard")
        XCTAssertNil(mustache.cursorOffset, "Literal provider output must never inject cursor")

        let percent = MacroRenderer.expand(
            content: "out: %script:hello.py%",
            clipboardText: "",
            environment: env
        )
        XCTAssertNil(percent.failure)
        XCTAssertEqual(percent.text, "out: {{upper:should-stay-literal}}")
    }

    func testSecretSnippetNeverInvokesProviderExecutor() {
        var invoked = false
        var env = MacroEnvironment.default
        env.allowExternalProvider = true
        env.isSecretSnippet = true
        env.providerExecutor = { _, _ in
            invoked = true
            return .output(text: "should-not-run", truncated: false)
        }

        let rendered = MacroRenderer.expand(
            content: "{{shell:echo secret}}",
            clipboardText: "",
            environment: env
        )
        XCTAssertFalse(invoked, "Secret snippets must never invoke the external macro provider")
        XCTAssertEqual(rendered.failure, .providerUnavailable)
    }

    func testMacroPreviewNeverInvokesProviderExecutor() {
        XCTAssertEqual(MacroPreview.render("branch: {{shell:git branch}}"), "branch: [shell]")
        XCTAssertEqual(MacroPreview.render("run: %script:foo.py%"), "run: [script]")
        XCTAssertTrue(MacroParser.containsProviderMacros("{{shell:echo hi}}"))
        XCTAssertTrue(MacroParser.containsProviderMacros("%script:foo.py%"))
        XCTAssertFalse(MacroParser.containsProviderMacros("{{date:iso}}"))
    }
}
