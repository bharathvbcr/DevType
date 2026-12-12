import XCTest
@testable import ExpanderEngine

/// The setup helper hands the user commands to paste into a terminal, so the commands have
/// to be right — a wrong flag or a stale URL is worse than no guidance at all.
///
/// Every fact asserted here was verified against the current whisper.cpp documentation and
/// a live request to the model host: the Homebrew formula is `whisper-cpp`, the binary is
/// `whisper-server`, the default port is 8080, the inference route is `/inference`, and the
/// ggml models live in `ggerganov/whisper.cpp` on Hugging Face.
final class WhisperServerSetupTests: XCTestCase {

    // MARK: - Commands

    func testInstallStepUsesTheRealHomebrewFormula() {
        let steps = WhisperServerSetup.steps(for: .notInstalled)
        guard let install = steps.first else { return XCTFail("No install step") }

        XCTAssertEqual(install.command, "brew install whisper-cpp")
        XCTAssertTrue(install.isPending)
    }

    func testRunStepUsesTheRealBinaryAndFlags() {
        let endpoint = URL(string: "http://127.0.0.1:9090/inference")!
        let steps = WhisperServerSetup.steps(for: .notInstalled, endpoint: endpoint)
        guard let run = steps.last else { return XCTFail("No run step") }

        XCTAssertTrue(run.command.hasPrefix("'whisper-server' "), "Wrong binary: \(run.command)")
        XCTAssertTrue(run.command.contains("--host 127.0.0.1"))
        XCTAssertTrue(run.command.contains("--port 9090"), "Port not taken from the endpoint")
        XCTAssertTrue(run.command.contains("-m "), "No model flag")
        XCTAssertTrue(run.command.contains("ggml-base.en.bin"))
    }

    /// The endpoint's port must flow into the run command, or the user starts a server the
    /// app is not talking to.
    func testRunCommandPortTracksTheConfiguredEndpoint() {
        for port in [8080, 8081, 9000] {
            let endpoint = URL(string: "http://127.0.0.1:\(port)/inference")!
            let steps = WhisperServerSetup.steps(for: .notInstalled, endpoint: endpoint)
            XCTAssertTrue(
                steps.last!.command.contains("--port \(port)"),
                "Run command did not use port \(port)"
            )
        }
    }

    func testRunStepUsesTheDetectedBinaryPath() {
        let binary = "/opt/homebrew/bin/whisper-cpp-server"
        let steps = WhisperServerSetup.steps(for: .installedNotRunning(binaryPath: binary))
        XCTAssertTrue(steps.last!.command.hasPrefix("'\(binary)' "))
    }

    func testRunStepShellQuotesTheDetectedBinaryPath() {
        let binary = "/tmp/whisper server'custom"
        let steps = WhisperServerSetup.steps(for: .installedNotRunning(binaryPath: binary))
        XCTAssertTrue(
            steps.last!.command.hasPrefix("'/tmp/whisper server'\"'\"'custom' "),
            "Detected executable was not shell quoted: \(steps.last!.command)"
        )
    }

    func testModelDownloadUsesTheGgmlRepository() {
        let url = WhisperServerSetup.modelDownloadURL()
        XCTAssertEqual(url.host, "huggingface.co")
        XCTAssertTrue(url.path.contains("ggerganov/whisper.cpp"))
        XCTAssertTrue(url.path.hasSuffix("ggml-base.en.bin"))
    }

    func testModelFilenameFollowsTheGgmlConvention() {
        XCTAssertEqual(WhisperServerSetup.modelFilename("base.en"), "ggml-base.en.bin")
        XCTAssertEqual(WhisperServerSetup.modelFilename("large-v3-turbo"), "ggml-large-v3-turbo.bin")
    }

    /// The download command must create the directory it writes into, or it fails on a
    /// clean machine — which is exactly the machine that needs it.
    func testDownloadCommandCreatesItsDirectory() {
        let steps = WhisperServerSetup.steps(for: .notInstalled)
        let download = steps[1]
        XCTAssertTrue(download.command.contains("mkdir -p"), "Download would fail on a clean machine")
        XCTAssertTrue(download.command.contains("curl"))
        XCTAssertTrue(download.command.contains(WhisperServerSetup.modelDownloadURL().absoluteString))
        XCTAssertTrue(download.command.contains("--disable"), "A user curlrc could weaken the policy")
        XCTAssertTrue(download.command.contains("--proto-redir '=https'"))
        XCTAssertTrue(download.command.contains("--max-filesize 147964211"))
        XCTAssertTrue(download.command.contains("%{url_effective}"))
        XCTAssertTrue(download.command.contains("https://*.hf.co/*"))
        XCTAssertTrue(download.command.contains("stat -f%z"))
        XCTAssertTrue(download.command.contains("147964211"))
        XCTAssertTrue(download.command.contains("shasum -a 256"))
        XCTAssertTrue(
            download.command.contains(
                "a03779c86df3323075f5e796cb2ce5029f00ec8869eee3fdfb897afe36c6d002"
            )
        )
        XCTAssertTrue(download.command.contains("mktemp"))
        XCTAssertTrue(download.command.contains("mv -f"))
    }

    func testUnsupportedModelCannotEnterGeneratedShellCommands() {
        let untrustedModel = "base.en'; touch /tmp/devtype-model-command-injection; echo '"
        let steps = WhisperServerSetup.steps(
            for: .installedNotRunning(binaryPath: "/usr/local/bin/whisper-server"),
            model: untrustedModel,
            modelStatus: .missing
        )

        XCTAssertEqual(steps[1].command, steps[2].command)
        XCTAssertTrue(steps[1].command.contains("No verified download manifest"))
        XCTAssertFalse(steps[1].command.contains(untrustedModel))
        XCTAssertFalse(steps[2].command.contains("touch"))
    }

    func testGeneratedDownloadCommandHasValidShellSyntax() throws {
        let command = WhisperServerSetup.steps(for: .notInstalled)[1].command
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-n", "-c", command]
        let errors = Pipe()
        process.standardError = errors

        try process.run()
        process.waitUntilExit()
        let errorText = String(
            decoding: errors.fileHandleForReading.readDataToEndOfFile(),
            as: UTF8.self
        )
        XCTAssertEqual(process.terminationStatus, 0, errorText)
    }

    // MARK: - Step pending state

    func testAllStepsPendingWhenNothingIsInstalled() {
        let steps = WhisperServerSetup.steps(for: .notInstalled)
        XCTAssertEqual(steps.count, 3)
        XCTAssertTrue(steps[0].isPending, "Install should be pending")
        XCTAssertTrue(steps[2].isPending, "Run should be pending")
    }

    func testInstallIsNotPendingOnceTheBinaryExists() {
        let steps = WhisperServerSetup.steps(for: .installedNotRunning(binaryPath: "/opt/homebrew/bin/whisper-server"))
        XCTAssertFalse(steps[0].isPending, "Install step still pending after install")
        XCTAssertTrue(steps[2].isPending, "Run step should still be pending")
    }

    func testNothingIsPendingWhenTheServerIsRunning() {
        let steps = WhisperServerSetup.steps(for: .running)
        XCTAssertFalse(steps[0].isPending)
        XCTAssertFalse(steps[2].isPending)
    }

    func testPendingCommandsOmitCompletedSteps() {
        let running = WhisperServerSetup.pendingCommands(for: .running)
        XCTAssertFalse(running.contains("brew install"))
        XCTAssertFalse(running.contains("--host 127.0.0.1"))

        let fresh = WhisperServerSetup.pendingCommands(for: .notInstalled)
        XCTAssertTrue(fresh.contains("brew install whisper-cpp"))
        XCTAssertTrue(fresh.contains("'whisper-server' --host"))
    }

    // MARK: - Detection

    /// Stock whisper-server has no `/health` handler. Readiness is its GET page at the
    /// request-path root, as documented by the upstream server implementation.
    func testReadinessProbeUsesTheServerRequestPathRoot() {
        XCTAssertEqual(
            WhisperServerSetup.readinessProbeURL(
                for: URL(string: "http://127.0.0.1:8080/inference")!
            ).absoluteString,
            "http://127.0.0.1:8080/"
        )
        XCTAssertEqual(
            WhisperServerSetup.readinessProbeURL(
                for: URL(string: "http://127.0.0.1:8080/api/inference")!
            ).absoluteString,
            "http://127.0.0.1:8080/api/"
        )
    }

    /// The probe path is computed, not left to `deletingLastPathComponent`, whose answer for a
    /// root or empty path differs by OS (macOS 14 turns `/` into `/../`). Every shape lands
    /// on an explicit request-path root and keeps host, port and percent-encoding.
    func testReadinessProbeIsAnExplicitRootForEveryPathShape() {
        let cases: [(String, String)] = [
            ("http://127.0.0.1:8080", "http://127.0.0.1:8080/"),
            ("http://127.0.0.1:8080/", "http://127.0.0.1:8080/"),
            ("http://127.0.0.1:8080//", "http://127.0.0.1:8080/"),
            ("http://127.0.0.1:8080/api/inference/", "http://127.0.0.1:8080/api/"),
            ("http://127.0.0.1:8080/a%20b/inference", "http://127.0.0.1:8080/a%20b/"),
            ("http://[::1]:9090/inference", "http://[::1]:9090/")
        ]
        for (endpoint, expected) in cases {
            XCTAssertEqual(
                WhisperServerSetup.readinessProbeURL(for: URL(string: endpoint)!).absoluteString,
                expected,
                endpoint
            )
        }
    }

    /// The spawned child is bound to 127.0.0.1 even when the saved endpoint says localhost or ::1.
    func testSpawnedChildProbeURLUsesTheBoundLoopbackAddress() {
        XCTAssertEqual(
            WhisperServerSetup.spawnedChildProbeURL(port: 8080).absoluteString,
            "http://127.0.0.1:8080/"
        )
        let localhost = URL(string: "http://localhost:18181/inference")!
        let probe = WhisperServerSetup.spawnedChildProbeURL(port: localhost.port ?? 8080)
        XCTAssertEqual(probe.scheme, "http")
        XCTAssertEqual(probe.host, "127.0.0.1")
        XCTAssertEqual(probe.port, 18_181)
        XCTAssertEqual(probe.path, "/")
        XCTAssertNotEqual(probe.host, localhost.host)

        let ipv6 = URL(string: "http://[::1]:9090/inference")!
        let ipv6Probe = WhisperServerSetup.spawnedChildProbeURL(port: ipv6.port ?? 8080)
        XCTAssertEqual(ipv6Probe.host, "127.0.0.1")
        XCTAssertEqual(ipv6Probe.port, 9090)
    }

    /// Inference follows the same bind as the probe, but keeps the saved path.
    func testSpawnedChildInferenceURLKeepsTheSavedPathOnBoundIPv4() {
        let cases: [(String, String)] = [
            ("http://localhost:18181/inference", "http://127.0.0.1:18181/inference"),
            ("http://[::1]:9090/inference", "http://127.0.0.1:9090/inference"),
            ("http://127.0.0.1:8080/inference", "http://127.0.0.1:8080/inference"),
            ("http://localhost/inference", "http://127.0.0.1:8080/inference"),
            ("https://127.0.0.1:28192/custom", "http://127.0.0.1:28192/custom"),
            ("http://localhost:18184/api/inference", "http://127.0.0.1:18184/api/inference"),
            ("http://127.0.0.1:8080/a%20b/inference", "http://127.0.0.1:8080/a%20b/inference"),
        ]
        for (raw, expected) in cases {
            let saved = URL(string: raw)!
            let inference = WhisperServerSetup.spawnedChildInferenceURL(
                port: saved.port ?? 8080,
                savedEndpoint: saved
            )
            XCTAssertEqual(inference.absoluteString, expected, raw)
            XCTAssertEqual(inference.scheme, "http", raw)
            XCTAssertEqual(inference.host, "127.0.0.1", raw)
            XCTAssertNotEqual(inference.absoluteString, WhisperServerSetup.spawnedChildProbeURL(port: saved.port ?? 8080).absoluteString)
        }
    }

    /// Ports the child is allowed to bind must survive both the spawn URL builder and the
    /// production reachability rewrite (`deletingLastPathComponent` on a root path).
    func testSpawnedChildProbeStaysOnTheBoundRootForEdgePorts() {
        for port in [1, 8080, 65_535] {
            let spawned = WhisperServerSetup.spawnedChildProbeURL(port: port)
            XCTAssertEqual(spawned.absoluteString, "http://127.0.0.1:\(port)/")
            XCTAssertEqual(spawned.path, "/")
            XCTAssertEqual(
                WhisperServerSetup.readinessProbeURL(for: spawned).absoluteString,
                spawned.absoluteString,
                "isReachable rewrites the post-launch probe away from /"
            )
        }
    }

    /// Stripping a custom path for the pre-launch reachability check must keep the saved host.
    /// The child bind address is a separate URL built only after that check.
    func testReadinessProbeKeepsTheSavedHostWhenStrippingACustomPath() {
        let localhost = URL(string: "http://localhost:18181/custom")!
        XCTAssertEqual(
            WhisperServerSetup.readinessProbeURL(for: localhost).absoluteString,
            "http://localhost:18181/"
        )
        let ipv6 = URL(string: "http://[::1]:18181/custom")!
        let stripped = WhisperServerSetup.readinessProbeURL(for: ipv6)
        XCTAssertEqual(stripped.port, 18_181)
        XCTAssertEqual(stripped.path, "/")
        XCTAssertNotEqual(stripped.host, "127.0.0.1")
        XCTAssertNotEqual(stripped.absoluteString, "http://127.0.0.1:18181/")
    }

    /// Detection must look where Homebrew actually installs, on both architectures.
    func testSearchPathsCoverBothHomebrewPrefixes() {
        XCTAssertTrue(WhisperServerSetup.searchPaths.contains("/opt/homebrew/bin/whisper-server"),
            "Apple Silicon Homebrew prefix missing")
        XCTAssertTrue(WhisperServerSetup.searchPaths.contains("/usr/local/bin/whisper-server"),
            "Intel Homebrew prefix missing")
    }

    /// An unreachable endpoint must report unreachable rather than hanging — this runs on
    /// every Preferences open.
    func testUnreachableEndpointReturnsQuickly() async {
        let start = Date()
        let reachable = await WhisperServerSetup.isReachable(
            endpoint: URL(string: "http://127.0.0.1:1/inference")!,
            timeout: 1.0
        )
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertFalse(reachable)
        XCTAssertLessThan(elapsed, 5.0, "Reachability probe took \(elapsed)s")
    }

    func testDetectFallsBackToFilesystemWhenUnreachable() async {
        let state = await WhisperServerSetup.detect(
            endpoint: URL(string: "http://127.0.0.1:1/inference")!,
            timeout: 0.5
        )
        // Whichever machine this runs on, an unreachable endpoint can never be `.running`.
        XCTAssertNotEqual(state, .running)
    }

    func testSummaryDistinguishesTheThreeStates() {
        let summaries = [
            WhisperServerSetup.summary(for: .running),
            WhisperServerSetup.summary(for: .installedNotRunning(binaryPath: "/x")),
            WhisperServerSetup.summary(for: .notInstalled),
        ]
        XCTAssertEqual(Set(summaries).count, 3, "States must be distinguishable to the user")
    }

    // MARK: - Audio payload

    /// whisper.cpp reads 16 kHz mono 16-bit PCM WAV. The header has to be right or the
    /// server rejects perfectly good audio.
    func testWavHeaderIsCanonical() throws {
        let pcm = Data(repeating: 0, count: 3200)   // 0.1s of 16 kHz mono int16
        let wav = WhisperAudioPayload.wavContainer(
            pcm: pcm, sampleRate: 16000, channels: 1, bitsPerSample: 16
        )

        XCTAssertEqual(wav.count, 44 + pcm.count, "Header must be exactly 44 bytes")
        XCTAssertEqual(String(decoding: wav[0..<4], as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: wav[8..<12], as: UTF8.self), "WAVE")
        XCTAssertEqual(String(decoding: wav[12..<16], as: UTF8.self), "fmt ")
        XCTAssertEqual(String(decoding: wav[36..<40], as: UTF8.self), "data")

        // Read the fixed-offset header fields directly.
        let sampleRate = wav.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 24, as: UInt32.self).littleEndian }
        let channels = wav.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 22, as: UInt16.self).littleEndian }
        let bits = wav.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 34, as: UInt16.self).littleEndian }
        let dataSize = wav.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 40, as: UInt32.self).littleEndian }

        XCTAssertEqual(sampleRate, 16000)
        XCTAssertEqual(channels, 1)
        XCTAssertEqual(bits, 16)
        XCTAssertEqual(Int(dataSize), pcm.count)
    }

    func testWavContainerHandlesEmptyAudio() {
        let wav = WhisperAudioPayload.wavContainer(
            pcm: Data(), sampleRate: 16000, channels: 1, bitsPerSample: 16
        )
        XCTAssertEqual(wav.count, 44)
    }

    func testWavConversionAcceptsExactBudgetAndRejectsTheNextByteBeforeAppending() throws {
        let inputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("whisper-payload-boundary-\(UUID().uuidString).wav")
        let pcm = Data(repeating: 0, count: 200)
        try WhisperAudioPayload.wavContainer(
            pcm: pcm,
            sampleRate: 16000,
            channels: 1,
            bitsPerSample: 16
        ).write(to: inputURL)
        defer { try? FileManager.default.removeItem(at: inputURL) }

        let exactSize = 44 + pcm.count
        let exact = try WhisperAudioPayload.wav16kMono(
            from: inputURL,
            maximumWAVBytes: exactSize
        )
        XCTAssertEqual(exact.count, exactSize)

        XCTAssertThrowsError(
            try WhisperAudioPayload.wav16kMono(
                from: inputURL,
                maximumWAVBytes: exactSize - 1
            )
        ) { error in
            let failure = error as? VoiceFailure
            XCTAssertEqual(failure?.stage, .recognition)
            XCTAssertEqual(failure?.code, .captureBackpressure)
            XCTAssertEqual(failure?.artifactState, .durable)
        }
    }

    // MARK: - Bundled helper & model catalog

    func testBundledBinaryDiscoveryAndSymlinkEscapeRejection() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-bundle-test-\(UUID().uuidString)")
        let appURL = root.appendingPathComponent("DevType.app")
        let helpersDir = appURL.appendingPathComponent("Contents/Helpers")
        let infoPlist = appURL.appendingPathComponent("Contents/Info.plist")
        try FileManager.default.createDirectory(at: helpersDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict><key>CFBundleIdentifier</key><string>com.devtype.test</string></dict></plist>".utf8)
            .write(to: infoPlist)
        let bundle = try XCTUnwrap(Bundle(url: appURL))
        XCTAssertTrue(WhisperServerSetup.isRunningFromAppBundle(bundle: bundle))
        XCTAssertNil(WhisperServerSetup.bundledBinaryPath(in: bundle))

        // Regular executable inside Contents/Helpers is accepted.
        let helperURL = helpersDir.appendingPathComponent("whisper-server")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: helperURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helperURL.path)

        let discovered = WhisperServerSetup.bundledBinaryPath(in: bundle)
        XCTAssertEqual(
            discovered.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path },
            helperURL.resolvingSymlinksInPath().path
        )
        XCTAssertTrue(WhisperServerSetup.isUsingBundledBinary(bundle: bundle))

        // Symlink escaping outside the app bundle must be rejected.
        let outsideURL = root.appendingPathComponent("outside-whisper-server")
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: outsideURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: outsideURL.path)
        try FileManager.default.removeItem(at: helperURL)
        try FileManager.default.createSymbolicLink(at: helperURL, withDestinationURL: outsideURL)
        XCTAssertNil(WhisperServerSetup.bundledBinaryPath(in: bundle))
    }

    func testBundledAppStepsOmitHomebrewInstallStep() {
        let steps = WhisperServerSetup.steps(for: .notInstalled, isBundledApp: true)
        XCTAssertEqual(steps.count, 2)
        XCTAssertFalse(steps.contains(where: { $0.command.contains("brew install") }))

        let pending = WhisperServerSetup.pendingCommands(for: .notInstalled, isBundledApp: true)
        XCTAssertFalse(pending.contains("brew install"))
        XCTAssertTrue(
            WhisperServerController.StartFailure.notInstalled
                .userMessage(isBundledApp: true)
                .contains("Reinstall DevType")
        )
        XCTAssertTrue(
            WhisperServerController.StartFailure.notInstalled
                .userMessage(isBundledApp: false)
                .contains("brew install whisper-cpp")
        )
    }

    func testWhisperModelCatalogEntriesAreVerifiedAndWarnOnEnglishOnlyMismatch() {
        let ids = WhisperModelCatalog.models.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "Catalog model IDs must be unique")
        XCTAssertEqual(ids.count, 10)
        for model in WhisperModelCatalog.models {
            XCTAssertEqual(model.sha256.count, 64, "Invalid sha256 for \(model.id)")
            XCTAssertGreaterThan(model.byteCount, 0, "Invalid byteCount for \(model.id)")
            let policyArtifact = WhisperModelDownloadPolicy.artifact(for: model.id)
            XCTAssertEqual(policyArtifact?.sha256, model.sha256, "Policy mismatch for \(model.id)")
            XCTAssertEqual(policyArtifact?.byteCount, model.byteCount, "Byte count mismatch for \(model.id)")
        }

        XCTAssertTrue(WhisperModelCatalog.requiresMultilingualWarning(model: "base.en", language: .auto))
        XCTAssertTrue(WhisperModelCatalog.requiresMultilingualWarning(model: "base.en", language: .ja))
        XCTAssertFalse(WhisperModelCatalog.requiresMultilingualWarning(model: "base.en", language: .en))
        XCTAssertFalse(WhisperModelCatalog.requiresMultilingualWarning(model: "base", language: .auto))
        XCTAssertFalse(WhisperModelCatalog.requiresMultilingualWarning(model: "large-v3-turbo-q5_0", language: .ko))
        XCTAssertTrue(
            WhisperModelCatalog.requiresMultilingualWarning(
                model: "small.en",
                language: .system,
                systemLocale: Locale(identifier: "ja_JP")
            )
        )
        XCTAssertFalse(
            WhisperModelCatalog.requiresMultilingualWarning(
                model: "small.en",
                language: .system,
                systemLocale: Locale(identifier: "en_US")
            )
        )
    }
}
