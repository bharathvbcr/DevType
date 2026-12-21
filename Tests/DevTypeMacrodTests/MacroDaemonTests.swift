import Darwin
import Foundation
import XCTest
@testable import DevTypeMacrodCore
@testable import ExpanderEngine

/// Unit and integration tests for `devtype-macrod`: allowlist policy, working-directory
/// confinement, per-command timeouts, output byte caps, and end-to-end AF_UNIX round-trips.
final class MacroDaemonTests: XCTestCase {

    // MARK: - Allowlist Policy

    func testEmptyAllowlistDeniesByDefault() {
        let config = MacroDaemonConfig(
            allowlist: [],
            allowedWorkingDirectories: ["/private/tmp"],
            defaultWorkingDirectory: "/private/tmp"
        )
        XCTAssertEqual(
            MacroAllowlistPolicy.evaluate(kind: .shell, payload: "echo hi", config: config),
            .failure(.notAllowlisted)
        )
        XCTAssertEqual(
            MacroAllowlistPolicy.evaluate(kind: .script, payload: "/tmp/test.sh", config: config),
            .failure(.notAllowlisted)
        )
    }

    func testExactAndPrefixAllowlistMatching() {
        let config = MacroDaemonConfig(
            allowlist: [
                MacroAllowlistRule(id: "git-branch", kind: .shell, exactCommand: "git rev-parse --abbrev-ref HEAD"),
                MacroAllowlistRule(id: "git-status", kind: .shell, commandPrefix: "git status"),
                MacroAllowlistRule(id: "py-helper", kind: .script, exactCommand: "python3 /usr/local/bin/helper.py")
            ],
            allowedWorkingDirectories: ["/private/tmp"],
            defaultWorkingDirectory: "/private/tmp"
        )

        // Exact shell match
        if case .success = MacroAllowlistPolicy.evaluate(
            kind: .shell,
            payload: "git rev-parse --abbrev-ref HEAD",
            config: config
        ) {
            // ok
        } else {
            XCTFail("Exact shell command should be allowed")
        }
        // Prefix shell match
        if case .success = MacroAllowlistPolicy.evaluate(
            kind: .shell,
            payload: "git status --short",
            config: config
        ) {
            // ok
        } else {
            XCTFail("Prefix shell command should be allowed")
        }
        // Kind isolation: script rule must not allow shell request
        XCTAssertEqual(
            MacroAllowlistPolicy.evaluate(kind: .shell, payload: "python3 /usr/local/bin/helper.py", config: config),
            .failure(.notAllowlisted)
        )
        // Unlisted command denied
        XCTAssertEqual(
            MacroAllowlistPolicy.evaluate(kind: .shell, payload: "rm -rf /", config: config),
            .failure(.notAllowlisted)
        )
        // Empty payload denied
        XCTAssertEqual(
            MacroAllowlistPolicy.evaluate(kind: .shell, payload: "   ", config: config),
            .failure(.emptyPayload)
        )
    }

    // MARK: - Command Runner

    func testCommandRunnerExecutesAllowlistedShellAndEnforcesTimeout() throws {
        let tmpDir = "/private/tmp/dtmd-run-\(getpid())-\(UUID().uuidString.prefix(8))"
        try FileManager.default.createDirectory(atPath: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: tmpDir) }

        let config = MacroDaemonConfig(
            socketPath: tmpDir + "/macro.sock",
            allowlist: [
                MacroAllowlistRule(id: "hello", kind: .shell, exactCommand: "printf hello-macro"),
                MacroAllowlistRule(id: "slow", kind: .shell, exactCommand: "sleep 5", timeoutMs: 150)
            ],
            allowedWorkingDirectories: [tmpDir],
            defaultWorkingDirectory: tmpDir,
            defaultTimeoutMs: 500,
            maxOutputBytes: 1_024
        )

        let okPlan = try MacroAllowlistPolicy.evaluate(
            kind: .shell,
            payload: "printf hello-macro",
            config: config
        ).get()
        XCTAssertEqual(MacroCommandRunner.run(okPlan), .success(output: "hello-macro", truncated: false))

        let slowPlan = try MacroAllowlistPolicy.evaluate(
            kind: .shell,
            payload: "sleep 5",
            config: config
        ).get()
        XCTAssertEqual(MacroCommandRunner.run(slowPlan), .timedOut)
    }

    func testCommandRunnerEnforcesWorkingDirectoryPolicy() {
        let config = MacroDaemonConfig(
            socketPath: "/private/tmp/dtmd-wd/macro.sock",
            allowlist: [
                MacroAllowlistRule(id: "echo", kind: .shell, exactCommand: "echo hi")
            ],
            allowedWorkingDirectories: ["/private/tmp"],
            defaultWorkingDirectory: "/nonexistent/outside/dir"
        )
        XCTAssertEqual(
            MacroAllowlistPolicy.evaluate(kind: .shell, payload: "echo hi", config: config),
            .failure(.workingDirectoryDenied)
        )
    }

    // MARK: - End-to-End AF_UNIX Server + MacroProviderClient

    func testDaemonServerAndClientEndToEndRoundTrip() throws {
        let dir = "/private/tmp/dtmd-e2e-\(getpid())-\(UUID().uuidString.prefix(8))"
        let socketPath = dir + "/macro.sock"
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let config = MacroDaemonConfig(
            socketPath: socketPath,
            allowlist: [
                MacroAllowlistRule(id: "from-daemon", kind: .shell, exactCommand: "printf 'from-daemon'")
            ],
            allowedWorkingDirectories: [FileManager.default.homeDirectoryForCurrentUser.path, "/private/tmp"],
            defaultWorkingDirectory: "/private/tmp",
            defaultTimeoutMs: 2_000,
            maxOutputBytes: 4_096
        )
        let server = MacroDaemonServer(socketPath: socketPath, config: config)
        try server.bindAndListen()
        DispatchQueue.global(qos: .userInitiated).async {
            server.runLoop()
        }
        defer { server.stop() }

        let client = MacroProviderClient(socketPath: socketPath, timeout: 2.0)

        let probe = client.probeConnectionBlocking(isEnabled: true)
        XCTAssertEqual(probe.state, .connected(allowlistActive: true, ruleCount: 1))
        XCTAssertTrue(probe.isConnected)

        let allowed = client.executeBlocking(kind: .shell, payload: "printf 'from-daemon'")
        XCTAssertEqual(allowed, .output(text: "from-daemon", truncated: false))

        let refused = client.executeBlocking(kind: .shell, payload: "whoami")
        XCTAssertEqual(refused, .refused(reason: "not_allowlisted"))
    }
}
