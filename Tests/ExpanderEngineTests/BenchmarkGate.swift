import XCTest
@testable import ExpanderEngine

/// Canonical regression gate for `DEVTYPE_BENCH=1` benchmarks.
///
/// A benchmark that only prints cannot fail, so a regression back to O(n²) passes every gate.
/// This helper turns a timing into a verdict against a documented ceiling.
///
/// API (all times are milliseconds):
/// - `requireBenchMode()`: throws `XCTSkip` unless `DEVTYPE_BENCH=1`. Call first in each bench test.
/// - `measure(_:warmup:runs:_:)`: runs `body` `warmup` times unrecorded, then `runs` times,
///   and returns the minimum. Min-of-N rejects scheduler noise; a real regression raises the floor.
/// - `interleaved(_:_:warmup:rounds:)`: A/B comparison. Alternates A,B,A,B... so thermal and
///   load drift hit both sides equally, and returns each side's minimum.
/// - `growthMinimums(rounds:base:scaled:_:)`: for growth-curve tests, which run in every suite
///   (no `DEVTYPE_BENCH`). Each size's least thread CPU time, interleaved, in seconds.
/// - `verdict(measuredMs:ceilingMs:)`: pure pass/fail decision (testable without XCTFail).
/// - `assertWithin(_:ceilingMs:warmup:runs:file:line:_:)`: `measure`, print, and `XCTFail`
///   with measured vs ceiling when exceeded. Returns the measurement.
///
/// Ceilings are deliberately generous: about 10x the release-build number measured when the
/// benchmark was written (see each call site for the derivation). They catch algorithmic
/// regressions (O(n²), accidental main-thread I/O), not 20% drift. Debug builds run 3-10x slower
/// than release, so the gate is only meaningful in release configuration; in debug it still
/// prints and still enforces (a debug run under the ceiling is under it in release too).
enum BenchmarkGate {

    struct Verdict: Equatable {
        let measuredMs: Double
        let ceilingMs: Double
        var passed: Bool { measuredMs <= ceilingMs }
    }

    struct ManifestMetric: Codable, Equatable {
        let id: String
        let label: String
        let suite: String
        let measuredMs: Double?
        let ceilingMs: Double
        let runs: Int
        let warmup: Int
        let passed: Bool
        let comparisonLabel: String?
        let comparisonMs: Double?
        let status: String?

        init(
            id: String,
            label: String,
            suite: String,
            measuredMs: Double?,
            ceilingMs: Double,
            runs: Int,
            warmup: Int,
            passed: Bool,
            comparisonLabel: String? = nil,
            comparisonMs: Double? = nil,
            status: String? = nil
        ) {
            self.id = id
            self.label = label
            self.suite = suite
            self.measuredMs = measuredMs
            self.ceilingMs = ceilingMs
            self.runs = runs
            self.warmup = warmup
            self.passed = passed
            self.comparisonLabel = comparisonLabel
            self.comparisonMs = comparisonMs
            self.status = status
        }
    }

    struct Manifest: Codable, Equatable {
        let schemaVersion: Int
        let generatedAt: String
        let commitSha: String
        let releaseVersion: String
        let macOSVersion: String
        let cpuArchitecture: String
        let buildConfiguration: String
        let metrics: [ManifestMetric]
    }

    private final class ManifestStore: @unchecked Sendable {
        private let lock = NSLock()
        private var recordedByPath: [String: [String: ManifestMetric]] = [:]

        func record(metric: ManifestMetric, manifestURL: URL) throws {
            let key = manifestURL.standardizedFileURL.path
            let snapshot: [ManifestMetric] = lock.withLock {
                var table = recordedByPath[key] ?? [:]
                table[metric.id] = metric
                recordedByPath[key] = table
                return table.values.sorted { $0.id < $1.id }
            }
            let manifest = BenchmarkGate.buildManifest(metrics: snapshot)
            try BenchmarkGate.writeManifest(manifest, to: manifestURL)
        }

        func reset(manifestURL: URL) {
            let key = manifestURL.standardizedFileURL.path
            lock.withLock {
                recordedByPath.removeValue(forKey: key)
            }
        }
    }

    private static let manifestStore = ManifestStore()

    static func defaultManifestURL(sourceFile: StaticString = #filePath) -> URL {
        if let override = ProcessInfo.processInfo.environment["DEVTYPE_BENCH_MANIFEST"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        let repoRoot = URL(fileURLWithPath: "\(sourceFile)")
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return repoRoot
            .appendingPathComponent("docs", isDirectory: true)
            .appendingPathComponent("benchmarks", isDirectory: true)
            .appendingPathComponent("latest.json", isDirectory: false)
    }

    private static func repoRootURL(sourceFile: StaticString = #filePath) -> URL {
        URL(fileURLWithPath: "\(sourceFile)")
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func runGit(_ arguments: [String], in directory: URL) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = arguments
        process.currentDirectoryURL = directory
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let output = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (output?.isEmpty == false) ? output : nil
        } catch {
            return nil
        }
    }

    static func buildManifest(
        metrics: [ManifestMetric],
        now: Date = Date(),
        environment: [String: String] = ProcessInfo.processInfo.environment,
        sourceFile: StaticString = #filePath
    ) -> Manifest {
        let root = repoRootURL(sourceFile: sourceFile)
        let commitSha = environment["DEVTYPE_BENCH_COMMIT"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty ?? runGit(["rev-parse", "HEAD"], in: root) ?? "unknown"
        let releaseVersion = environment["DEVTYPE_BENCH_VERSION"]?.trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty ?? runGit(["describe", "--tags", "--always"], in: root) ?? "unknown"

        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        let macOSVersion = "\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)"

        #if arch(arm64)
        let cpuArchitecture = "arm64"
        #elseif arch(x86_64)
        let cpuArchitecture = "x86_64"
        #else
        let cpuArchitecture = "unknown"
        #endif

        let defaultBuildConfig: String
        #if DEBUG
        defaultBuildConfig = "debug"
        #else
        defaultBuildConfig = "release"
        #endif
        let buildConfiguration = environment["DEVTYPE_BENCH_BUILD_CONFIG"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty ?? defaultBuildConfig

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]

        return Manifest(
            schemaVersion: 1,
            generatedAt: formatter.string(from: now),
            commitSha: commitSha,
            releaseVersion: releaseVersion,
            macOSVersion: macOSVersion,
            cpuArchitecture: cpuArchitecture,
            buildConfiguration: buildConfiguration,
            metrics: metrics
        )
    }

    static func writeManifest(_ manifest: Manifest, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(manifest)
        data.append(0x0A)
        try data.write(to: url, options: .atomic)
    }

    static func slugifyMetricID(_ label: String) -> String {
        let lowered = label.lowercased()
        var result = ""
        var previousWasUnderscore = false
        for scalar in lowered.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                result.unicodeScalars.append(scalar)
                previousWasUnderscore = false
            } else if !previousWasUnderscore && !result.isEmpty {
                result.append("_")
                previousWasUnderscore = true
            }
        }
        while result.hasSuffix("_") {
            result.removeLast()
        }
        return result.isEmpty ? "benchmark" : result
    }

    static func recordMetric(
        _ metric: ManifestMetric,
        manifestURL: URL? = nil,
        forceWrite: Bool = false
    ) {
        guard forceWrite || ProcessInfo.processInfo.environment["DEVTYPE_BENCH"] == "1" else {
            return
        }
        let targetURL = manifestURL ?? defaultManifestURL()
        try? manifestStore.record(metric: metric, manifestURL: targetURL)
    }

    static func resetManifestStore(for manifestURL: URL) {
        manifestStore.reset(manifestURL: manifestURL)
    }

    static func requireBenchMode() throws {
        guard ProcessInfo.processInfo.environment["DEVTYPE_BENCH"] == "1" else {
            throw XCTSkip("set DEVTYPE_BENCH=1 to run benchmarks")
        }
    }

    private static func elapsedMs(
        now: () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        _ body: () -> Void
    ) -> Double {
        let start = now()
        body()
        return Double(now() &- start) / 1_000_000
    }

    /// Minimum of `runs` timed executions after `warmup` untimed ones.
    ///
    /// `now` is the clock. Tests pass a counter so a loaded machine cannot turn a one
    /// millisecond sleep into a failure of the min-of-N rule.
    static func measure(
        warmup: Int = 1,
        runs: Int = 5,
        now: @escaping () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        _ body: () -> Void
    ) -> Double {
        precondition(runs > 0 && warmup >= 0, "runs must be positive")
        for _ in 0..<warmup { body() }
        var best = Double.infinity
        for _ in 0..<runs { best = min(best, elapsedMs(now: now, body)) }
        return best
    }

    /// Alternating A/B minimums. Returns `(a, b)` in milliseconds.
    static func interleaved(
        warmup: Int = 1, rounds: Int = 5, _ a: () -> Void, _ b: () -> Void
    ) -> (a: Double, b: Double) {
        precondition(rounds > 0 && warmup >= 0, "rounds must be positive")
        for _ in 0..<warmup { a(); b() }
        var bestA = Double.infinity, bestB = Double.infinity
        for _ in 0..<rounds {
            bestA = min(bestA, elapsedMs(a))
            bestB = min(bestB, elapsedMs(b))
        }
        return (bestA, bestB)
    }

    /// What a scaled-up input costs next to the base one, for tests that pin a growth curve
    /// rather than an absolute time. Returns each size's least time in seconds, so the caller
    /// asserts on `scaled / base`.
    ///
    /// The clock is the thread's CPU time, not elapsed time: a full suite on a loaded machine
    /// deschedules the test and pages it in from swap, and wall-clock charged that to whichever
    /// size it landed on — once reading ×8 for work that was ×2.6, and a single sample per size
    /// read ×3.1 to ×4.5 for linear work under ×2. Each size is still measured `rounds` times,
    /// interleaved, keeping the least, because CPU time alone does not even out which core the
    /// thread ran on or what it was contending with. The base reading is floored at half a
    /// millisecond so timer resolution cannot dominate the ratio on a fast machine.
    static func growthMinimums<Input>(
        rounds: Int = 7,
        base: Input,
        scaled: Input,
        _ run: (Input) -> Void
    ) -> (base: Double, scaled: Double) {
        precondition(rounds > 0, "rounds must be positive")
        func seconds(_ input: Input) -> Double {
            let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            run(input)
            return Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started) / 1_000_000_000
        }

        run(base)  // warm
        run(scaled)
        var bestBase = Double.infinity
        var bestScaled = Double.infinity
        for _ in 0..<rounds {
            bestBase = min(bestBase, seconds(base))
            bestScaled = min(bestScaled, seconds(scaled))
        }
        return (max(bestBase, 0.0005), bestScaled)
    }

    static func verdict(measuredMs: Double, ceilingMs: Double) -> Verdict {
        Verdict(measuredMs: measuredMs, ceilingMs: ceilingMs)
    }

    @discardableResult
    static func assertWithin(
        _ label: String,
        metricID: String? = nil,
        suite: String = "ExpanderEngineTests",
        ceilingMs: Double,
        warmup: Int = 1,
        runs: Int = 5,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ body: () -> Void
    ) -> Double {
        let ms = measure(warmup: warmup, runs: runs, body)
        print(String(format: "  %-46@ %8.2f ms (ceiling %.0f ms)", label as NSString, ms, ceilingMs))
        let result = verdict(measuredMs: ms, ceilingMs: ceilingMs)
        let roundedMs = (ms * 10_000).rounded() / 10_000
        recordMetric(
            ManifestMetric(
                id: metricID ?? slugifyMetricID(label),
                label: label,
                suite: suite,
                measuredMs: roundedMs,
                ceilingMs: ceilingMs,
                runs: runs,
                warmup: warmup,
                passed: result.passed,
                status: "measured"
            )
        )
        if !result.passed {
            XCTFail(
                String(format: "%@: min-of-%d %.2f ms exceeds ceiling %.0f ms", label, runs, ms, ceilingMs),
                file: file, line: line
            )
        }
        return ms
    }

    static func recordInterleaved(
        id: String,
        label: String,
        suite: String = "ExpanderEngineTests",
        measuredMs: Double,
        comparisonLabel: String,
        comparisonMs: Double,
        ceilingMs: Double,
        warmup: Int = 1,
        rounds: Int
    ) {
        let roundedMeasured = (measuredMs * 10_000).rounded() / 10_000
        let roundedComparison = (comparisonMs * 10_000).rounded() / 10_000
        recordMetric(
            ManifestMetric(
                id: id,
                label: label,
                suite: suite,
                measuredMs: roundedMeasured,
                ceilingMs: ceilingMs,
                runs: rounds,
                warmup: warmup,
                passed: verdict(measuredMs: measuredMs, ceilingMs: ceilingMs).passed,
                comparisonLabel: comparisonLabel,
                comparisonMs: roundedComparison,
                status: "measured"
            )
        )
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

/// Always runs (no `DEVTYPE_BENCH`): proves the gate can fail. A deliberately quadratic
/// reference for the "which triggers extend this one?" question, the shape `TriggerPrefixScan`
/// replaced, must be flagged by `BenchmarkGate.verdict` against a ceiling that the linear-ish
/// implementation passes. Sizes and ratios are chosen so the margin is orders of magnitude, not
/// a timing coin-flip.
final class BenchmarkGateSelfTests: XCTestCase {

    private func keys(_ count: Int) -> [String] { (0..<count).map { ";trigger\($0)" } }

    /// The pre-fix algorithm: every key against every key, folding inside the inner loop.
    private func quadraticExtensionCount(_ keys: [String]) -> Int {
        var total = 0
        for (i, key) in keys.enumerated() {
            for (j, other) in keys.enumerated() where i != j {
                if other.lowercased().hasPrefix(key) && other != key { total += 1 }
            }
        }
        return total
    }

    private func scanExtensionCount(_ keys: [String]) -> Int {
        let scan = TriggerPrefixScan(foldedKeys: keys)
        var total = 0
        for index in keys.indices { scan.forEachStrictExtension(of: index) { _ in total += 1 } }
        return total
    }

    func testGateFlagsQuadraticReferenceAndPassesScan() {
        let input = keys(1_000)
        XCTAssertEqual(quadraticExtensionCount(input), scanExtensionCount(input),
                       "reference must do the same work as the implementation it stands in for")

        let times = BenchmarkGate.interleaved(
            warmup: 1, rounds: 2,
            { _ = scanExtensionCount(input) },
            { _ = quadraticExtensionCount(input) }
        )
        // Ceiling an order of magnitude above the good implementation, with a floor so a
        // sub-millisecond scan does not make the ceiling noise-sized.
        let ceiling = max(10 * times.a, 5)
        XCTAssertTrue(BenchmarkGate.verdict(measuredMs: times.a, ceilingMs: ceiling).passed,
                      "the scan must pass its own ceiling")
        let slow = BenchmarkGate.verdict(measuredMs: times.b, ceilingMs: ceiling)
        XCTAssertFalse(slow.passed,
                       "gate failed to flag a quadratic regression: \(times.b) ms vs ceiling \(ceiling) ms")
        print(String(format: "  gate self-test: scan %.2f ms, quadratic %.2f ms, ceiling %.2f ms",
                     times.a, times.b, ceiling))
    }

    func testMeasureReturnsMinimumAndRunsWarmup() {
        var calls = 0
        var cursor: UInt64 = 0
        // Warmup is the fastest sample. Folding it into the minimum would report 0.1 ms.
        let advancesNs: [UInt64] = [100_000, 20_000_000, 30_000_000, 40_000_000]
        var index = 0
        let best = BenchmarkGate.measure(warmup: 1, runs: 3, now: { cursor }) {
            calls += 1
            cursor &+= advancesNs[index]
            index += 1
        }
        XCTAssertEqual(calls, 4)
        XCTAssertEqual(best, 20, accuracy: 0.0001, "min-of-N must ignore the warmup sample")
    }

    func testVerdictBoundary() {
        XCTAssertTrue(BenchmarkGate.verdict(measuredMs: 10, ceilingMs: 10).passed)
        XCTAssertFalse(BenchmarkGate.verdict(measuredMs: 10.01, ceilingMs: 10).passed)
    }

    func testManifestWriterProducesStructuredJSON() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BenchmarkManifestSelfTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let manifestURL = directory.appendingPathComponent("latest.json")
        BenchmarkGate.resetManifestStore(for: manifestURL)

        let metric = BenchmarkGate.ManifestMetric(
            id: "self_test.sample",
            label: "Self test sample",
            suite: "BenchmarkGateSelfTests",
            measuredMs: 1.25,
            ceilingMs: 15,
            runs: 5,
            warmup: 1,
            passed: true,
            status: "measured"
        )
        BenchmarkGate.recordMetric(metric, manifestURL: manifestURL, forceWrite: true)

        let data = try Data(contentsOf: manifestURL)
        let decoded = try JSONDecoder().decode(BenchmarkGate.Manifest.self, from: data)
        XCTAssertEqual(decoded.schemaVersion, 1)
        XCTAssertFalse(decoded.macOSVersion.isEmpty)
        XCTAssertFalse(decoded.cpuArchitecture.isEmpty)
        XCTAssertFalse(decoded.buildConfiguration.isEmpty)
        XCTAssertEqual(decoded.metrics, [metric])
    }
}
