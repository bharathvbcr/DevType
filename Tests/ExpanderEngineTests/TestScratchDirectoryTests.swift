import Foundation
import TestWindowShield
import XCTest
@testable import ExpanderEngine

/// A test process must not leave files in the shared temporary directory.
///
/// `SupportDirectory.testDirectory` and many tests make folders there that nothing removed: one
/// machine had collected over 7,000 `DevType-tests-*` folders holding about 15 GB. `TestWindowShield`
/// gives each process its own temporary directory and removes it at exit; these tests fail if that
/// stops working. The two end-to-end ones run a real second test process, because the removal
/// happens after the last test of a process, where no test inside it can look.
final class TestScratchDirectoryTests: XCTestCase {
    private static let fixtureModeKey = "DEVTYPE_SCRATCH_FIXTURE"
    private static let pathMarker = "SCRATCH-FIXTURE-ROOT:"

    override func setUpWithError() throws {
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["DEVTYPE_TEST_SHARED_TMP"] == "1",
            "DEVTYPE_TEST_SHARED_TMP=1 uses the shared temporary directory on purpose"
        )
    }

    func testTemporaryDirectoryBelongsToThisProcess() throws {
        let scratch = try XCTUnwrap(DTTestScratchDirectory(), "the private temporary directory is not installed")
        XCTAssertEqual(FileManager.default.temporaryDirectory.path, scratch)
        XCTAssertTrue((scratch as NSString).lastPathComponent.hasPrefix("devtype-test-scratch.\(getpid())."))
        XCTAssertTrue(SupportDirectory.devType.path.hasPrefix(scratch + "/"), "default stores write outside the private directory")
        XCTAssertNotEqual(NSTemporaryDirectory(), scratch, "NSTemporaryDirectory() is redirected now; drop the ban on it")
    }

    // MARK: - A second test process

    /// Only does something inside the process `runFixture` starts: leaves files the way tests do.
    func testFixtureLeavesFilesBehind() throws {
        guard let mode = ProcessInfo.processInfo.environment[Self.fixtureModeKey] else {
            throw XCTSkip("fixture for the end-to-end tests in this class")
        }
        let root = SupportDirectory.devType.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: SupportDirectory.devType, withIntermediateDirectories: true)
        try Data("left behind".utf8).write(to: SupportDirectory.file("snippets.json"))
        print("\(Self.pathMarker)\(root.path)")
        fflush(stdout)
        if mode == "crash" { kill(getpid(), SIGKILL) }
    }

    func testAProcessThatExitsLeavesNothingBehind() throws {
        let run = try runFixture(mode: "exit")
        XCTAssertEqual(run.reason, .exit)
        XCTAssertEqual(run.status, 0, run.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.root), "\(run.root) outlived its test process")
    }

    func testAKilledProcessIsSweptByTheNextOne() throws {
        let killed = try runFixture(mode: "crash")
        XCTAssertEqual(killed.reason, .uncaughtSignal)
        // The signal and the printed path prove it left its folder. Checking for the folder here would
        // race: under `--parallel` any other test process that starts now may already have swept it.

        _ = try runFixture(mode: "exit")
        XCTAssertFalse(FileManager.default.fileExists(atPath: killed.root), "the next test process did not sweep \(killed.root)")
        let own = try XCTUnwrap(DTTestScratchDirectory())
        XCTAssertTrue(FileManager.default.fileExists(atPath: own), "the sweep removed a live process's folder")
    }

    private struct FixtureRun {
        let root: String
        let status: Int32
        let reason: Process.TerminationReason
        let output: String
    }

    private func runFixture(mode: String) throws -> FixtureRun {
        let runner = try XCTUnwrap(Bundle.main.executableURL)
        try XCTSkipUnless(runner.lastPathComponent == "xctest", "needs the xctest command line runner, not \(runner.lastPathComponent)")

        let process = Process()
        process.executableURL = runner
        process.arguments = [
            "-XCTest", "ExpanderEngineTests.TestScratchDirectoryTests/testFixtureLeavesFilesBehind",
            Bundle(for: Self.self).bundlePath
        ]
        var environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("XCTest") }
        environment[Self.fixtureModeKey] = mode
        // Under `--coverage` the fixture must not overwrite this process's profile.
        environment["LLVM_PROFILE_FILE"] = "/dev/null"
        process.environment = environment

        let log = FileManager.default.temporaryDirectory.appendingPathComponent("fixture-\(UUID().uuidString).log")
        XCTAssertTrue(FileManager.default.createFile(atPath: log.path, contents: nil))
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        process.standardOutput = handle
        process.standardError = handle

        let finished = expectation(description: "fixture process exited")
        process.terminationHandler = { _ in finished.fulfill() }
        try process.run()
        guard XCTWaiter().wait(for: [finished], timeout: 120) == .completed else {
            kill(process.processIdentifier, SIGKILL)
            throw FixtureError.timedOut
        }

        let output = try String(contentsOf: log, encoding: .utf8)
        let line = output.split(separator: "\n").first { $0.hasPrefix(Self.pathMarker) }
        let root = try XCTUnwrap(line, "the fixture did not run:\n\(output)").dropFirst(Self.pathMarker.count)
        return FixtureRun(
            root: String(root), status: process.terminationStatus, reason: process.terminationReason, output: output
        )
    }

    private enum FixtureError: Error { case timedOut }

    // MARK: - What the sweep may touch

    func testSweepRemovesOnlyFoldersWhoseProcessIsGone() throws {
        let fm = FileManager.default
        let parent = fm.temporaryDirectory.appendingPathComponent("sweep-\(UUID().uuidString)", isDirectory: true)
        let outside = fm.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data().write(to: outside.appendingPathComponent("keep"))

        let gone = Process()
        gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try gone.run()
        gone.waitUntilExit()
        let dead = gone.processIdentifier

        let stale = ["devtype-test-scratch.\(dead).0123abcd", "devtype-test-scratch.\(getpid()).0123abcd"]
        let kept = [
            "devtype-test-scratch.\(getppid()).0123abcd", // a live process
            "devtype-test-scratch.1.0123abcd", // a live process this user may not signal
            "DevType-tests-\(dead)", // the old name: no owner recorded
            "DevType-tests-12345678-90AB-4CDE-8F01-234567890ABC", // the old name, starting with digits
            "devtype-test-scratch.\(dead)", // not the whole name
            "devtype-test-scratch.\(dead).0123abcd.bak",
            "devtype-test-scratch.\(dead).ABCD0123", // not the lowercase this hook writes
            "devtype-test-scratch.99999999999999999999.0123abcd",
            "someone-elses-folder"
        ]
        for name in stale + kept {
            let deep = parent.appendingPathComponent(name).appendingPathComponent("a/b", isDirectory: true)
            try fm.createDirectory(at: deep, withIntermediateDirectories: true)
            let file = deep.appendingPathComponent("file")
            try Data("x".utf8).write(to: file)
        }
        // What tests really leave: a read-only folder, a locked file, a link out of the tree.
        let deep = parent.appendingPathComponent(stale[0]).appendingPathComponent("a/b", isDirectory: true)
        try fm.createSymbolicLink(at: deep.appendingPathComponent("link"), withDestinationURL: outside)
        XCTAssertEqual(chflags(deep.appendingPathComponent("file").path, UInt32(UF_IMMUTABLE)), 0)
        XCTAssertEqual(chmod(deep.path, 0o500), 0)

        DTRemoveStaleTestScratch(parent.path)

        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: parent.path)), Set(kept))
        XCTAssertTrue(fm.fileExists(atPath: outside.appendingPathComponent("keep").path), "the sweep followed a link out of the tree")
        DTRemoveStaleTestScratch(parent.appendingPathComponent("missing").path)
    }

    // MARK: - The one way around it

    /// `NSTemporaryDirectory()` is a C function the redirect cannot reach.
    func testNoTestUsesNSTemporaryDirectory() throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let files = try XCTUnwrap(FileManager.default.enumerator(at: tests, includingPropertiesForKeys: nil))
        var scanned = 0
        for case let file as URL in files where file.pathExtension == "swift" && file.lastPathComponent != "TestScratchDirectoryTests.swift" {
            scanned += 1
            let source = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(
                source.contains("NSTemporaryDirectory()"),
                "\(file.lastPathComponent): use FileManager.default.temporaryDirectory, which is removed when the test process exits"
            )
        }
        XCTAssertGreaterThan(scanned, 100, "the scan did not find the test sources")
    }
}
