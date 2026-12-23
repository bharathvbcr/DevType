import BenchmarkTestSupport
import Foundation
import XCTest
@testable import ExpanderEngine

/// Dedicated benchmarks for per-group directory library persistence (`LibraryDirectoryFormat`)
/// covering full directory writes, single-group differential writes, and full directory reads.
///
/// - Tier 1 tests run on every CI build with `DEVTYPE_BENCH` unset.
/// - Tier 2 tests require `DEVTYPE_BENCH=1` and emit `DEVTYPE_BENCH_RESULT` JSON metrics.
final class LibraryDirectoryBenchmarkTests: XCTestCase {
    private enum Ceiling {
        static let writeFull2000Ms: Double = 500
        static let writeDiff1Of20Ms: Double = 150
        static let readFull2000Ms: Double = 400
    }

    private static let benchmarkSuite = "LibraryDirectoryBenchmarkTests"

    private static func makeDocument(groupCount: Int, snippetsPerGroup: Int) -> SnippetDocument {
        let groups = (0..<groupCount).map { groupIndex in
            let snippets = (0..<snippetsPerGroup).map { snippetIndex in
                SnippetModel(
                    title: "Group \(groupIndex) Snippet \(snippetIndex)",
                    triggerKeyword: ";g\(groupIndex)s\(snippetIndex)",
                    replacementText: "Body payload for group \(groupIndex), snippet \(snippetIndex).",
                    isCaseSensitive: false,
                    requireWordBoundary: true
                )
            }
            return SnippetGroup(name: "Group \(groupIndex)", snippets: snippets)
        }
        return SnippetDocument(
            schemaVersion: SnippetDocument.currentSchemaVersion,
            groups: groups,
            secrets: []
        )
    }

    private func makeTempDirectory(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-libdir-bench-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    // MARK: - Tier 1: Always-on thread-CPU scaling and differential-write checks

    func testAlgorithmicDirectoryDifferentialWriteBeatsFullWrite() throws {
        let baseDoc = Self.makeDocument(groupCount: 20, snippetsPerGroup: 50)
        let fullDir = try makeTempDirectory("algo-full")
        let diffDir = try makeTempDirectory("algo-diff")

        let initialWrite = try LibraryDirectoryFormat.writeDirectory(at: diffDir, document: baseDoc)
        var currentDigests = initialWrite.fileDigests
        var toggle = 0

        let pair = BenchmarkGate.interleavedThreadCPU(
            warmup: 1,
            rounds: 5,
            {
                // Every group changes on every pass. `writeDirectory` skips a file whose bytes
                // already match, even with no previous digests, so changing one group here would
                // write one file on both sides and leave only the read-back cost to tell them apart.
                toggle += 1
                var doc = baseDoc
                for groupIndex in doc.groups.indices {
                    doc.groups[groupIndex].snippets[0].replacementText = "full-update-\(toggle)"
                }
                let result = try? LibraryDirectoryFormat.writeDirectory(
                    at: fullDir,
                    document: doc,
                    previousDigests: [:]
                )
                XCTAssertGreaterThanOrEqual(
                    result?.writtenRelativePaths.count ?? 0,
                    baseDoc.groups.count,
                    "the full side must rewrite every group file"
                )
            },
            {
                toggle += 1
                var doc = baseDoc
                doc.groups[0].snippets[0].replacementText = "diff-update-\(toggle)"
                if let result = try? LibraryDirectoryFormat.writeDirectory(
                    at: diffDir,
                    document: doc,
                    previousDigests: currentDigests
                ) {
                    XCTAssertEqual(result.writtenRelativePaths.count, 1)
                    currentDigests = result.fileDigests
                }
            }
        )
        XCTAssertLessThan(
            pair.b,
            pair.a,
            "Single-group differential write (\(pair.b) ms) must beat full directory write (\(pair.a) ms)"
        )
    }

    func testAlgorithmicDirectoryReadScalesSubQuadratically() throws {
        let baseDir = try makeTempDirectory("algo-read-5")
        let scaledDir = try makeTempDirectory("algo-read-20")
        _ = try LibraryDirectoryFormat.writeDirectory(
            at: baseDir,
            document: Self.makeDocument(groupCount: 5, snippetsPerGroup: 50)
        )
        _ = try LibraryDirectoryFormat.writeDirectory(
            at: scaledDir,
            document: Self.makeDocument(groupCount: 20, snippetsPerGroup: 50)
        )

        let growth = BenchmarkGate.growthMinimums(rounds: 5, base: baseDir, scaled: scaledDir) { dir in
            let read = LibraryDirectoryFormat.readDirectory(at: dir, coordinated: false)
            XCTAssertTrue(read.failures.isEmpty)
            XCTAssertNotNil(read.document)
        }
        let ratio = growth.scaled / growth.base
        XCTAssertLessThan(
            ratio,
            10.0,
            "4x directory library group count must scale sub-quadratically for readDirectory (\(growth.base)s -> \(growth.scaled)s, ratio \(ratio)x)"
        )
    }

    // MARK: - Tier 2: Release benchmark gate (DEVTYPE_BENCH=1)

    func testBenchDirectoryWriteFull2000Across20Groups() throws {
        try BenchmarkGate.requireBenchMode()
        let baseDoc = Self.makeDocument(groupCount: 20, snippetsPerGroup: 100)
        let dir = try makeTempDirectory("full-write-2000")
        var iteration = 0

        BenchmarkGate.assertWithin(
            "LibraryDirectoryFormat full write (2000 snippets / 20 groups)",
            metricID: "library_dir.write_full_2000",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.writeFull2000Ms,
            warmup: 1,
            runs: 5
        ) {
            iteration += 1
            var doc = baseDoc
            for groupIndex in doc.groups.indices {
                doc.groups[groupIndex].snippets[0].replacementText = "Full pass \(iteration) group \(groupIndex)"
            }
            do {
                let result = try LibraryDirectoryFormat.writeDirectory(at: dir, document: doc, previousDigests: [:])
                XCTAssertGreaterThanOrEqual(result.writtenRelativePaths.count, 20)
            } catch {
                XCTFail("Full directory write failed: \(error)")
            }
        }
    }

    func testBenchDirectoryWriteDifferentialSingleGroup2000() throws {
        try BenchmarkGate.requireBenchMode()
        let baseDoc = Self.makeDocument(groupCount: 20, snippetsPerGroup: 100)
        let dir = try makeTempDirectory("diff-write-2000")
        let initial = try LibraryDirectoryFormat.writeDirectory(at: dir, document: baseDoc)
        var digests = initial.fileDigests
        var iteration = 0

        BenchmarkGate.assertWithin(
            "LibraryDirectoryFormat differential write (1 of 20 groups / 2000 snippets)",
            metricID: "library_dir.write_diff_1_of_20",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.writeDiff1Of20Ms,
            warmup: 1,
            runs: 5
        ) {
            iteration += 1
            var doc = baseDoc
            doc.groups[0].snippets[0].replacementText = "Diff pass \(iteration)"
            do {
                let result = try LibraryDirectoryFormat.writeDirectory(
                    at: dir,
                    document: doc,
                    previousDigests: digests
                )
                XCTAssertEqual(result.writtenRelativePaths.count, 1)
                digests = result.fileDigests
            } catch {
                XCTFail("Differential directory write failed: \(error)")
            }
        }
    }

    func testBenchDirectoryReadFull2000Across20Groups() throws {
        try BenchmarkGate.requireBenchMode()
        let dir = try makeTempDirectory("read-full-2000")
        _ = try LibraryDirectoryFormat.writeDirectory(
            at: dir,
            document: Self.makeDocument(groupCount: 20, snippetsPerGroup: 100)
        )

        BenchmarkGate.assertWithin(
            "LibraryDirectoryFormat full read (2000 snippets / 20 groups)",
            metricID: "library_dir.read_full_2000",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.readFull2000Ms,
            warmup: 1,
            runs: 5
        ) {
            let result = LibraryDirectoryFormat.readDirectory(at: dir, coordinated: false)
            XCTAssertTrue(result.failures.isEmpty)
            XCTAssertEqual(result.document?.groups.count, 20)
        }
    }
}
