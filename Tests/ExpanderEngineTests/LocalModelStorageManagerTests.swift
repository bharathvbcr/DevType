import CryptoKit
import Foundation
import XCTest
@testable import ExpanderEngine

final class LocalModelStorageManagerTests: XCTestCase {
    private var tempDirectory: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevType-LocalModelTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        MockModelURLProtocol.reset()
    }

    override func tearDownWithError() throws {
        MockModelURLProtocol.reset()
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        try super.tearDownWithError()
    }

    private func makeTestSessionConfiguration() -> URLSessionConfiguration {
        let config = LocalModelStorageManager.makeEphemeralSessionConfiguration()
        config.protocolClasses = [MockModelURLProtocol.self]
        return config
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func testDownloadVerifiesSHA256InstallsAndDeletesCleanly() async throws {
        let payload = Data("GGUF-test-model-weights-0123456789".utf8)
        let digest = sha256Hex(payload)
        let url = try XCTUnwrap(URL(string: "https://huggingface.co/test/model/resolve/rev/test.gguf"))
        let model = CuratedLocalModel(
            id: "test-model-3b",
            displayName: "Test 3B",
            quantization: "Q4_K_M",
            parameterSummary: "3B",
            recommendedRAMGB: 8,
            byteCount: Int64(payload.count),
            contextSize: 4_096,
            downloadURL: url,
            sha256: digest,
            filename: "test-model-3b.gguf",
            isRecommended: true
        )

        MockModelURLProtocol.handler = { request in
            let response = try XCTUnwrap(HTTPURLResponse(
                url: request.url ?? url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Length": "\(payload.count)"]
            ))
            return (response, payload)
        }

        let manager = LocalModelStorageManager(
            catalog: [model],
            modelsDirectory: tempDirectory,
            sessionConfiguration: makeTestSessionConfiguration()
        )

        XCTAssertFalse(manager.isInstalled(modelID: model.id))
        XCTAssertEqual(manager.state(for: model.id), .notDownloaded)

        let installedURL = try await manager.downloadModel(id: model.id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: installedURL.path))
        XCTAssertTrue(manager.isInstalled(modelID: model.id))
        XCTAssertEqual(manager.state(for: model.id), .installed(byteCount: Int64(payload.count)))
        XCTAssertEqual(manager.totalInstalledBytes(), Int64(payload.count))

        try manager.deleteModel(id: model.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: installedURL.path))
        XCTAssertFalse(manager.isInstalled(modelID: model.id))
        XCTAssertEqual(manager.state(for: model.id), .notDownloaded)
        XCTAssertEqual(manager.totalInstalledBytes(), 0)
    }

    func testDownloadRejectsChecksumMismatchAndDoesNotInstall() async throws {
        let payload = Data("corrupted-model-bytes".utf8)
        let url = try XCTUnwrap(URL(string: "https://huggingface.co/test/model/resolve/rev/bad.gguf"))
        let model = CuratedLocalModel(
            id: "bad-checksum-model",
            displayName: "Bad Checksum",
            quantization: "Q4_K_M",
            parameterSummary: "3B",
            recommendedRAMGB: 8,
            byteCount: Int64(payload.count),
            contextSize: 4_096,
            downloadURL: url,
            sha256: String(repeating: "0", count: 64),
            filename: "bad-checksum.gguf"
        )

        MockModelURLProtocol.handler = { request in
            let response = try XCTUnwrap(HTTPURLResponse(
                url: request.url ?? url,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Length": "\(payload.count)"]
            ))
            return (response, payload)
        }

        let manager = LocalModelStorageManager(
            catalog: [model],
            modelsDirectory: tempDirectory,
            sessionConfiguration: makeTestSessionConfiguration()
        )

        do {
            _ = try await manager.downloadModel(id: model.id)
            XCTFail("Expected checksum mismatch failure")
        } catch let error as LocalModelStorageError {
            guard case .checksumMismatch = error else {
                return XCTFail("Expected checksumMismatch, got \(error)")
            }
        }

        XCTAssertFalse(manager.isInstalled(modelID: model.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: manager.fileURL(for: model).path))
    }

    func testRejectsInsecureAndNonAllowlistedURLs() throws {
        let manager = LocalModelStorageManager(
            catalog: [],
            modelsDirectory: tempDirectory,
            sessionConfiguration: makeTestSessionConfiguration()
        )

        let httpURL = try XCTUnwrap(URL(string: "http://huggingface.co/test/model.gguf"))
        let foreignHost = try XCTUnwrap(URL(string: "https://example.com/model.gguf"))
        let credentialed = try XCTUnwrap(URL(string: "https://user:pass@huggingface.co/test/model.gguf"))
        let validHF = try XCTUnwrap(URL(string: "https://huggingface.co/Qwen/Qwen2.5-3B-Instruct-GGUF/resolve/rev/m.gguf"))
        let validCDN = try XCTUnwrap(URL(string: "https://cdn-lfs.hf.co/repos/test.gguf"))

        XCTAssertFalse(manager.allowsDownloadURL(httpURL))
        XCTAssertFalse(manager.allowsDownloadURL(foreignHost))
        XCTAssertFalse(manager.allowsDownloadURL(credentialed))
        XCTAssertTrue(manager.allowsDownloadURL(validHF))
        XCTAssertTrue(manager.allowsDownloadURL(validCDN))
    }
}

private final class MockModelURLProtocol: URLProtocol {
    static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    static func reset() {
        handler = nil
    }

    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
