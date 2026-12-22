import Foundation
import XCTest
@testable import ExpanderEngine

final class SupportDirectoryTests: XCTestCase {
    func testTestProcessCannotResolveTheInstalledAppsSupportDirectory() throws {
        let realDirectory = try XCTUnwrap(FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first).appendingPathComponent("DevType", isDirectory: true).standardizedFileURL
        XCTAssertNotEqual(SupportDirectory.devType.standardizedFileURL, realDirectory)
        XCTAssertTrue(SupportDirectory.devType.standardizedFileURL.path.hasPrefix(
            FileManager.default.temporaryDirectory.standardizedFileURL.path
        ))
        XCTAssertEqual(SupportDirectory.devType, SupportDirectory.devType,
                       "Shared stores must resolve one stable directory for the test process.")
    }

    func testDefaultDiagnosticAndRecoveryPathsStayInsideTheTestRoot() {
        let root = SupportDirectory.devType
        XCTAssertEqual(VoiceDiagnosticsRecorder.terminalManifestURL.deletingLastPathComponent(), root)
        XCTAssertEqual(VoiceDiagnosticsRecorder.traceURL.deletingLastPathComponent(), root)
        XCTAssertEqual(SupportDirectory.voiceSessions.deletingLastPathComponent(), root)
        XCTAssertEqual(SupportDirectory.file("custom.db").deletingLastPathComponent(), root)
        XCTAssertEqual(SupportDirectory.file("custom.db").lastPathComponent, "custom.db")
        XCTAssertEqual(SnippetStore.defaultLocalSupportDirectory, root)
        XCTAssertEqual(InjectTimingStore.defaultFileURL().deletingLastPathComponent(), root)
    }

    func testSharedVoiceRecorderPersistsOnlyInTheIsolatedRoot() throws {
        let root = SupportDirectory.devType.standardizedFileURL
        guard root.path.hasPrefix(FileManager.default.temporaryDirectory.standardizedFileURL.path) else {
            return XCTFail("Refusing to run a persistence test against the installed app's data.")
        }
        let diagnostic = VoiceTerminalDiagnostic(
            outcome: .cancelled, code: .cancelled, stage: .audioCapture,
            provider: .audioCapture, locality: .onDevice, recoverability: .notApplicable
        )
        let recorder = VoiceDiagnosticsRecorder.shared
        XCTAssertEqual(recorder.recordTerminal(diagnostic), .persisted)
        XCTAssertTrue(recorder.recentTerminalDiagnostics().contains(diagnostic))
        let bytes = try Data(contentsOf: VoiceDiagnosticsRecorder.terminalManifestURL)
        XCTAssertFalse(bytes.isEmpty)
        XCTAssertEqual(VoiceDiagnosticsRecorder.terminalManifestURL.deletingLastPathComponent().standardizedFileURL, root)
    }

    func testDevTypeProductionFallbackWhenTestDirectoryIsNil() {
        let original = SupportDirectory.testDirectory
        defer { SupportDirectory.testDirectory = original }

        SupportDirectory.testDirectory = nil
        let fallback = SupportDirectory.devType
        XCTAssertEqual(fallback.lastPathComponent, "DevType")
        XCTAssertTrue(fallback.path.contains("Application Support") || fallback.path.contains(FileManager.default.temporaryDirectory.path))
    }

    /// The default stores once paired a scratch archive with the user's real login-keychain key, so
    /// a test that reset or purged the shared vault could have destroyed it.
    func testDefaultKeychainStoresNeverReachTheLoginKeychainFromATest() {
        XCTAssertTrue(SupportDirectory.isTestHost)
        let diagnostics = SecretAccessDiagnostics()
        XCTAssertTrue(ConsolidatedSecretBackingStore.defaultTier(diagnostics: diagnostics) is InMemorySecretBackingStore)
        XCTAssertTrue(WritingStyleMemoryStore.defaultKeyStore() is InMemoryWritingStyleKeyStore)
        XCTAssertNotEqual(
            ProviderAPIKeyStore.keychainService(GeminiAPIKeyStore.defaultServiceName),
            GeminiAPIKeyStore.defaultServiceName
        )
    }

    func testDefaultKeychainStoresUseTheLoginKeychainInTheApp() {
        let diagnostics = SecretAccessDiagnostics()
        XCTAssertTrue(
            ConsolidatedSecretBackingStore.defaultTier(diagnostics: diagnostics, isTestHost: false)
                is KeychainSecretBackingStore
        )
        XCTAssertTrue(WritingStyleMemoryStore.defaultKeyStore(isTestHost: false) is KeychainWritingStyleKeyStore)
        XCTAssertEqual(
            ProviderAPIKeyStore.keychainService(GeminiAPIKeyStore.defaultServiceName, isTestHost: false),
            GeminiAPIKeyStore.defaultServiceName
        )
    }
}
