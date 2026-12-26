import BenchmarkTestSupport
import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import ExpanderEngine

/// Measures the audit's headline paths against the *real* types, not standalone reproductions.
/// Set `DEVTYPE_BENCH=1` to run; skipped otherwise so CI is not timing-sensitive.
///
/// Each benchmark asserts a ceiling through `BenchmarkGate` (min-of-N, see BenchmarkGate.swift).
/// Ceilings are about 10x a release-build number, rounded up, with a 15 ms floor for
/// sub-millisecond paths where 10x would sit inside scheduler noise. The constants below were
/// set from the 2026-10-12 sample. Re-measured 2026-10-14 in release on this worktree (min-of-N);
/// every constant still holds, and that sample is the number beside each constant. Smaller
/// sizes in a loop reuse the 2,000-size ceiling (they can only be faster).
/// Run the gate in release (`-DDEBUG` is needed because other test files use `#if DEBUG` hooks):
/// `DEVTYPE_BENCH=1 swift test -c release -Xswiftc -enable-testing -Xswiftc -DDEBUG --filter AuditBenchmark`.
/// B1 re-measured 29.04 ms (min of 7). The 2026-10-12 sample was 266.12 ms, before the matcher
/// build moved off the main thread. The number still bounds the whole chain: encode, coordinated
/// read-back, two SHA-256 passes, the atomic write, and the waited snapshot. The digest stays.
final class AuditBenchmarkTests: XCTestCase {

    /// Ceilings in milliseconds; latest recorded release timings live in `docs/benchmarks/devtype-claims.json`.
    private enum Ceiling {
        static let p1TriggerConflicts2000: Double = 25
        static let p2PrefixIndex2000: Double = 15
        static let p2ViableExtension8000: Double = 25             // 2,000 hasViableExtension queries @ 8,000 triggers via O(log N) binary search
        static let p3Matcher20kKeystrokes: Double = 40
        static let p4CachedSearch1kKeystrokes2000: Double = 60
        static let p6Localization200k: Double = 1_500
        static let r1RegexBound1kKeystrokes: Double = 1_500        // calibrated release ceiling (~10x release min-of-5, 15 ms floor) at 32 regexes
        static let r2ParameterizedBound1kKeystrokes: Double = 50   // calibrated release ceiling (~10x release min-of-5, 15 ms floor) at 128 parameterized triggers
        static let preDeliveryURLCacheHit10k: Double = 15          // 10,000 BrowserURLBridge.cachedURL lock+dictionary lookups (15 ms floor)
        static let preDeliveryURLResolveStub100: Double = 50       // 100 BrowserURLBridge.resolveBlocking cold misses with injected queryExecutor
        static let preDeliveryScriptSpawn10: Double = 500          // 10 ScriptMacroRunner.runSync /bin/sh -c "printf ok" spawns
        static let tapCallbackScoped1000: Double = 50              // 1,000 synthetic CGEvent keystrokes through handleTapEvent with scope/window/exec rules
        static let tapCallbackRepetition1000: Double = 100         // 1,000 synthetic CGEvent keystrokes with repetition detection active across Return/Tab endings
        static let repetitionDetectorEviction500: Double = 60      // 100 distinct eligible phrases recorded into a full 500-entry TypedRepetitionDetector
        static let repeatedPhraseLookup2000: Double = 100          // worst-case non-matching RepeatedPhraseLookup scan over 2,000 snippets
        static let b1SaveToSnapshot2000: Double = 3_000
        static let b1DirectorySaveToSnapshot2000: Double = 3_000
    }

    private func library(_ count: Int) -> [SnippetGroup] {
        let snippets = (0..<count).map { index in
            SnippetModel(
                title: "Snippet \(index)",
                triggerKeyword: ";trigger\(index)",
                replacementText: String(repeating: "Lorem ipsum dolor sit amet. ", count: 6),
                isCaseSensitive: false,
                requireWordBoundary: true
            )
        }
        return [SnippetGroup(name: "All", snippets: snippets)]
    }

    // MARK: - Tier 1: Always-on algorithmic and interleaved A/B checks (no DEVTYPE_BENCH)

    func testAlgorithmicP1TriggerConflictsScalesSubQuadratically() {
        let base = library(250)
        let scaled = library(1_000)
        let growth = BenchmarkGate.growthMinimums(rounds: 5, base: base, scaled: scaled) { groups in
            _ = SnippetStore.triggerConflicts(in: groups)
        }
        let ratio = growth.scaled / growth.base
        XCTAssertLessThan(
            ratio,
            10.0,
            "4x library size must scale sub-quadratically for triggerConflicts (\(growth.base)s -> \(growth.scaled)s, ratio \(ratio)x)"
        )
    }

    func testAlgorithmicP2PrefixIndexBuildScalesSubQuadratically() {
        let base = library(250)[0].snippets
        let scaled = library(1_000)[0].snippets
        let growth = BenchmarkGate.growthMinimums(rounds: 5, base: base, scaled: scaled) { snippets in
            _ = TriggerPrefixIndex(snippets: snippets)
        }
        let ratio = growth.scaled / growth.base
        XCTAssertLessThan(
            ratio,
            10.0,
            "4x library size must scale sub-quadratically for TriggerPrefixIndex (\(growth.base)s -> \(growth.scaled)s, ratio \(ratio)x)"
        )
    }

    func testAlgorithmicB6ClipboardPreviewWindowBeatsFullFold() {
        let text = String(repeating: "line\n", count: 100_000)
        let pair = BenchmarkGate.interleavedThreadCPU(warmup: 1, rounds: 5, {
            _ = CommandPaletteCatalog.clippedClipboardPreview(text)
        }, {
            let folded = text.replacingOccurrences(of: "\n", with: " ")
            _ = folded.count > 80 ? String(folded.prefix(77)) + "…" : folded
        })
        XCTAssertLessThan(
            pair.a,
            pair.b,
            "clipping the window (\(pair.a) ms) must beat folding the whole paste (\(pair.b) ms)"
        )
    }

    func testAlgorithmicB8ConflictScanOnceBeatsRepeatedScan() {
        let groups = library(200)
        let pair = BenchmarkGate.interleavedThreadCPU(warmup: 1, rounds: 3, {
            _ = SnippetStore.triggerConflicts(in: groups)
        }, {
            for _ in 0..<20 { _ = SnippetStore.triggerConflicts(in: groups) }
        })
        XCTAssertLessThan(
            pair.a,
            pair.b,
            "single conflict scan (\(pair.a) ms) must beat repeated per-row scans (\(pair.b) ms)"
        )
    }

    func testAlgorithmicB5UsageSortHoistBeatsPerCompareLock() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AuditBenchmark-algo-usage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = SnippetStore(fileURL: directory.appendingPathComponent("library.json"))
        // Sort the IDs. Copying whole snippets into the comparator cost both sides the same and left
        // the lookups as about 20% of the time, within runner noise.
        let ids = library(500)[0].snippets.map(\.id)
        // A hundred sorts a side: one is short enough for a single stall to decide it.
        let pair = BenchmarkGate.interleavedThreadCPU(warmup: 1, rounds: 9, {
            for _ in 0..<100 {
                let counts = store.usageCountsByID()
                _ = ids.sorted { (counts[$0] ?? 0) > (counts[$1] ?? 0) }
            }
        }, {
            for _ in 0..<100 {
                _ = ids.sorted { store.usageCount(forSnippetID: $0) > store.usageCount(forSnippetID: $1) }
            }
        })
        XCTAssertLessThan(
            pair.a,
            pair.b,
            "hoisted usage sort (\(pair.a) ms) must beat per-compare locking (\(pair.b) ms)"
        )
    }

    // MARK: - Tier 2: Release benchmarks (DEVTYPE_BENCH=1)

    func testP1ConflictDetection() throws {
        try BenchmarkGate.requireBenchMode()
        for size in [500, 1_000, 2_000] {
            let groups = library(size)
            BenchmarkGate.assertWithin(
                "P1 triggerConflicts @ \(size)",
                metricID: "audit.p1_trigger_conflicts_\(size)",
                ceilingMs: Ceiling.p1TriggerConflicts2000
            ) {
                _ = SnippetStore.triggerConflicts(in: groups)
            }
        }
    }

    func testP2PrefixIndexBuild() throws {
        try BenchmarkGate.requireBenchMode()
        for size in [500, 1_000, 2_000] {
            let snippets = library(size)[0].snippets
            BenchmarkGate.assertWithin(
                "P2 TriggerPrefixIndex @ \(size)",
                metricID: "audit.p2_prefix_index_\(size)",
                ceilingMs: Ceiling.p2PrefixIndex2000
            ) {
                _ = TriggerPrefixIndex(snippets: snippets)
            }
        }
    }

    /// Measures `TriggerPrefixIndex.hasViableExtension(after:)` (binary search over sorted keys)
    /// against the previous O(N) linear scan over `allKeysLowercased` at 500, 2,000, and 8,000
    /// triggers. Interleaved so thermal and load drift hit both sides equally.
    func testP2ViableExtensionLookup() throws {
        try BenchmarkGate.requireBenchMode()
        let queries = (0..<2_000).map { index in
            index.isMultiple(of: 4)
                ? ";trigger\(index % 100)"
                : ";miss\(index % 500)"
        }
        for size in [500, 2_000, 8_000] {
            let snippets = library(size)[0].snippets
            let index = TriggerPrefixIndex(snippets: snippets)
            let allKeysLowercased = snippets.map { $0.triggerKeyword.lowercased() }
            let allKeyLengthsLowercased = allKeysLowercased.map { $0.count }
            let maxKeyLength = allKeyLengthsLowercased.max() ?? 0

            let pair = BenchmarkGate.interleaved(rounds: 5, {
                for query in queries {
                    _ = index.hasViableExtension(after: query)
                }
            }, {
                for query in queries {
                    guard !query.isEmpty, query.count < maxKeyLength else { continue }
                    let folded = query.lowercased()
                    let foldedCount = folded.count
                    for keyIndex in allKeysLowercased.indices where allKeyLengthsLowercased[keyIndex] > foldedCount {
                        if allKeysLowercased[keyIndex].hasPrefix(folded) { break }
                    }
                }
            })

            print(String(
                format: "  P2 hasViableExtension x2k @ %4d: binary %8.2f ms vs linear %8.2f ms",
                size, pair.a, pair.b
            ))
            BenchmarkGate.recordMetric(
                id: "audit.p2_viable_extension_\(size)",
                suite: "AuditBenchmarkTests",
                measuredMs: pair.a,
                ceilingMs: Ceiling.p2ViableExtension8000,
                label: "P2 hasViableExtension x2k @ \(size)",
                comparisonMs: pair.b
            )
            XCTAssertLessThan(
                pair.a, pair.b,
                "binary search should beat linear scan at \(size) triggers"
            )
            let result = BenchmarkGate.verdict(measuredMs: pair.a, ceilingMs: Ceiling.p2ViableExtension8000)
            if !result.passed {
                XCTFail(String(
                    format: "P2 hasViableExtension @ %d: %.2f ms exceeds ceiling %.0f ms",
                    size, pair.a, Ceiling.p2ViableExtension8000
                ))
            }
        }
    }

    func testP3MatcherKeystroke() throws {
        try BenchmarkGate.requireBenchMode()
        var snippets = library(500)[0].snippets
        snippets.append(SnippetModel(
            title: "Long",
            triggerKeyword: ";" + String(repeating: "z", count: 60),
            replacementText: "x",
            isCaseSensitive: false,
            requireWordBoundary: false
        ))
        let matcher = AbbreviationMatcher(snippets: snippets)
        let chars = Array("hello world this is what a user types while working ok now!")
        BenchmarkGate.assertWithin(
            "P3 matcher x20k keystrokes (longest 61)",
            metricID: "audit.p3_matcher_20k",
            ceilingMs: Ceiling.p3Matcher20kKeystrokes
        ) {
            for _ in 0..<20_000 { _ = matcher.match(characters: chars) }
        }
    }

    /// #179: regex triggers run on the CGEventTap thread for every keystroke the literal and
    /// parameterized tables miss. This pins that cost at the per-snapshot compile bound, with a
    /// delimiter as the last character so every delimiter-mode regex actually runs.
    func testRegexTriggerKeystrokeCostAtTheSnapshotBound() throws {
        try BenchmarkGate.requireBenchMode()
        var snippets = library(500)[0].snippets
        for index in 0..<(AbbreviationMatcher.maxCompiledRegexTriggers + 8) {
            snippets.append(SnippetModel(
                title: "Regex \(index)",
                triggerKeyword: #":t"# + "\(index)" + #"-(?P<a>[a-z0-9]+)(?:-(?P<b>\d{1,8}))?"#,
                replacementText: "{{a}} {{b}}",
                delimiterModeOverride: index.isMultiple(of: 4) ? .immediate : .keepDelimiter,
                isRegexTrigger: true
            ))
        }
        let matcher = AbbreviationMatcher(snippets: snippets)
        XCTAssertEqual(matcher.uncompilableRegexTriggers, [])
        XCTAssertEqual(matcher.compiledRegexCount, AbbreviationMatcher.maxCompiledRegexTriggers)
        XCTAssertEqual(matcher.regexTriggersOverBudget.count, 8)
        let chars = Array("hello world this is what a user types while working on it now o ")
        XCTAssertEqual(chars.count, 64)
        XCTAssertNil(matcher.match(characters: chars))
        BenchmarkGate.assertWithin(
            "R1 matcher x1k keystrokes, \(AbbreviationMatcher.maxCompiledRegexTriggers) regex triggers, 64-char buffer",
            metricID: "audit.r1_regex_bound_1k",
            ceilingMs: Ceiling.r1RegexBound1kKeystrokes
        ) {
            for _ in 0..<1_000 { _ = matcher.match(characters: chars) }
        }
    }

    /// Parameterized triggers run on the CGEventTap thread after a literal miss on every
    /// delimiter-terminated keystroke (and on every keystroke when custom delimiters are present).
    /// This pins that cost at the per-snapshot compile bound on a 64-character delimiter-terminated
    /// buffer so scanning covers every start position.
    func testParameterizedTriggerKeystrokeCostAtTheSnapshotBound() throws {
        try BenchmarkGate.requireBenchMode()
        let bound = ParameterizedTriggerMatcher.maxCompiledParameterizedTriggers
        var snippets = library(500)[0].snippets
        for index in 0..<(bound + 8) {
            let trigger = index.isMultiple(of: 2)
                ? ":p\(index)-{a:alnum}"
                : ":p\(index)-{a:word}/{b:digits}"
            snippets.append(SnippetModel(
                title: "Param \(index)",
                triggerKeyword: trigger,
                replacementText: "{{a}}",
                isParameterizedTrigger: true
            ))
        }
        let matcher = AbbreviationMatcher(snippets: snippets)
        XCTAssertEqual(matcher.parameterizedMatcher.count, bound)
        XCTAssertEqual(matcher.parameterizedMatcher.parameterizedTriggersOverBudget.count, 8)
        let chars = Array("hello world this is what a user types while working on it now o ")
        XCTAssertEqual(chars.count, 64)
        XCTAssertNil(matcher.match(characters: chars))
        BenchmarkGate.assertWithin(
            "R2 matcher x1k keystrokes, \(bound) param triggers, 64-char buffer",
            metricID: "audit.r2_param_bound_1k",
            ceilingMs: Ceiling.r2ParameterizedBound1kKeystrokes
        ) {
            for _ in 0..<1_000 { _ = matcher.match(characters: chars) }
        }
    }

    /// Pre-delivery URL verification: measures O(1) `BrowserURLBridge.cachedURL` hits on the tap
    /// thread and cold-miss `BrowserURLBridge.resolveBlocking` dispatch overhead on `processingQueue`
    /// using injected closures so CI never invokes live browsers or Automation TCC.
    func testPreDeliveryBrowserURLBridgeBenchmark() throws {
        try BenchmarkGate.requireBenchMode()
        let stubURL = "https://github.com/bharathvbcr/DevType/pull/1"
        let bridge = BrowserURLBridge(
            queryExecutor: { _ in .url(stubURL) },
            permissionProbe: { _ in .authorized },
            axURLResolver: { _, _ in .url(stubURL) }
        )
        let hitKey = BrowserURLCacheKey(processID: 4_201, windowTitle: "Pull Request #1 - GitHub")
        bridge.storeURL(stubURL, for: hitKey)
        XCTAssertEqual(bridge.cachedURL(for: hitKey), stubURL)

        BenchmarkGate.assertWithin(
            "Pre-delivery URL cache hit x10k",
            metricID: "audit.pre_delivery_url_cache_hit_10k",
            ceilingMs: Ceiling.preDeliveryURLCacheHit10k
        ) {
            for _ in 0..<10_000 {
                _ = bridge.cachedURL(for: hitKey)
            }
        }

        let coldKeys = (0..<100).map { index in
            BrowserURLCacheKey(processID: 4_202, windowTitle: "Tab \(index)")
        }
        let chromeBundleID = BrowserURLBridge.SupportedBrowser.chrome.bundleID
        let warmupKey = BrowserURLCacheKey(processID: 4_203, windowTitle: "Warmup")
        XCTAssertEqual(
            bridge.resolveBlocking(key: warmupKey, bundleID: chromeBundleID),
            .url(stubURL)
        )

        BenchmarkGate.assertWithin(
            "Pre-delivery URL resolveBlocking stub x100",
            metricID: "audit.pre_delivery_url_resolve_stub_100",
            ceilingMs: Ceiling.preDeliveryURLResolveStub100
        ) {
            bridge.invalidate(processID: 4_202)
            for key in coldKeys {
                _ = bridge.resolveBlocking(key: key, bundleID: chromeBundleID)
            }
        }
    }

    /// Pre-delivery script macro spawn: measures `ScriptMacroRunner.runSync` process spawn,
    /// scrubbed environment setup, pipe drain, and waitpid reaping for a fast `/bin/sh` command.
    func testPreDeliveryScriptMacroSpawnBenchmark() throws {
        try BenchmarkGate.requireBenchMode()
        let descriptor = ScriptCommandDescriptor(kind: .shell, command: "printf ok", syntax: .mustache)
        XCTAssertEqual(ScriptMacroRunner.runSync(descriptor, timeout: 2.0), .success("ok"))

        BenchmarkGate.assertWithin(
            "Pre-delivery script spawn x10",
            metricID: "audit.pre_delivery_script_spawn_10",
            ceilingMs: Ceiling.preDeliveryScriptSpawn10
        ) {
            for _ in 0..<10 {
                _ = ScriptMacroRunner.runSync(descriptor, timeout: 2.0)
            }
        }
    }

    func testP4SearchPerKeystroke() throws {
        try BenchmarkGate.requireBenchMode()
        for size in [1_000, 2_000] {
            let groups = library(size)
            let libraryID = UUID()
            SnippetSearch.invalidateIndexCache()
            _ = SnippetSearch.run(query: "trigger1", in: groups, limit: 40, revision: 7, libraryID: libraryID)
            BenchmarkGate.assertWithin(
                "P4 cached search x1k keystrokes @ \(size)",
                metricID: "audit.p4_cached_search_\(size)",
                ceilingMs: Ceiling.p4CachedSearch1kKeystrokes2000
            ) {
                for index in 0..<1_000 {
                    _ = SnippetSearch.run(
                        query: "trigger\(index % 50)", in: groups, limit: 40, revision: 7, libraryID: libraryID
                    )
                }
            }
        }
    }

    func testP6LocalizationLookup() throws {
        try BenchmarkGate.requireBenchMode()
        let loc = LocalizationManager()
        BenchmarkGate.assertWithin(
            "P6 loc.s x200k",
            metricID: "audit.p6_localization_200k",
            ceilingMs: Ceiling.p6Localization200k
        ) {
            for _ in 0..<200_000 { _ = loc.s("common.cancel") }
        }
    }

    /// B1: a library save at 2,000 snippets, through the real store, with the production listener
    /// shape. `applySnippetSnapshot` builds the matcher off the main thread; this bench waits
    /// so the number still includes that build.
    ///
    /// The coordinated whole-file read and the SHA-256 digest are unchanged. They are the
    /// §1.13 race guard and the backup source. Skipping the hash on size and mtime would
    /// weaken that check. Release 2026-10-14 measured the whole chain at 29.04 ms (min of 7,
    /// ceiling 3000). That closes the I/O part of B1: it is not worth a weaker guard.
    func testB1LibrarySaveToSnapshotRebuild() throws {
        try BenchmarkGate.requireBenchMode()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AuditBenchmark-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "AuditBenchmark.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let file = directory.appendingPathComponent("snippets.json")
        let store = SnippetStore(
            location: .init(fileURL: file, expectsExistingLibrary: false),
            deviceDefaults: defaults, localSupportDirectory: directory,
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
        let engine = EventTapEngine()
        var rebuilds = 0
        store.addListener { snippets in
            let semaphore = DispatchSemaphore(value: 0)
            engine.applySnippetSnapshot(snippets) { semaphore.signal() }
            semaphore.wait()
            rebuilds += 1
        }
        var groups = library(2_000)
        var toggle = false
        let ms = BenchmarkGate.assertWithin(
            "B1 save -> listener -> snapshot @ 2000",
            metricID: "audit.b1_save_to_snapshot_2000",
            ceilingMs: Ceiling.b1SaveToSnapshot2000,
            runs: 7
        ) {
            toggle.toggle()
            groups[0].snippets[0].enabled = toggle
            let outcome = store.saveGroups(groups)
            XCTAssertTrue(outcome == .saved || { if case .savedWithoutBackup = outcome { return true }; return false }(),
                          "save must reach disk: \(outcome)")
        }
        XCTAssertGreaterThan(rebuilds, 1, "listener must have fired on save (took \(ms) ms)")
        XCTAssertEqual(engine.matchSnapshot.snippets.count, 2_000)
        XCTAssertFalse(engine.lastSnippetSnapshotBuiltOnMain,
                       "the waited production hop must build the matcher off the main thread")
    }

    /// B1 (per-group `LibraryDirectoryFormat`): a 2,000-snippet library partitioned across 10 groups
    /// persisted in a real `.devtype` per-group directory, measuring differential save + off-main
    /// snapshot rebuild alongside legacy monolithic `snippets.json`.
    func testB1DirectoryLibrarySaveToSnapshotRebuild() throws {
        try BenchmarkGate.requireBenchMode()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AuditBenchmark-dir-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "AuditBenchmark.dir.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let seedFile = directory.appendingPathComponent("snippets.json")
        let seedStore = SnippetStore(
            location: .init(fileURL: seedFile, expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
        let allSnippets = library(2_000)[0].snippets
        var groups: [SnippetGroup] = (0..<10).map { groupIndex in
            let start = groupIndex * 200
            let slice = Array(allSnippets[start..<(start + 200)])
            return SnippetGroup(name: "Group \(groupIndex)", snippets: slice)
        }
        XCTAssertTrue(seedStore.saveGroups(groups).didSave)

        let packageURL = directory.appendingPathComponent("Library.devtype", isDirectory: true)
        let migration = seedStore.migrateToDirectoryLibrary(at: packageURL)
        XCTAssertTrue(migration.success, migration.message ?? "Per-group migration failed")
        XCTAssertTrue(LibraryDirectoryFormat.isDirectoryLibrary(at: packageURL))

        let dirStore = SnippetStore(
            location: .init(fileURL: packageURL, expectsExistingLibrary: true),
            deviceDefaults: defaults,
            localSupportDirectory: directory,
            watcherFactory: { _ in nil },
            secretStore: SecretStore(backing: InMemorySecretBackingStore())
        )
        groups = dirStore.loadGroups()
        XCTAssertEqual(groups.count, 10)

        let engine = EventTapEngine()
        var rebuilds = 0
        dirStore.addListener { snippets in
            let semaphore = DispatchSemaphore(value: 0)
            engine.applySnippetSnapshot(snippets) { semaphore.signal() }
            semaphore.wait()
            rebuilds += 1
        }

        var toggle = false
        let ms = BenchmarkGate.assertWithin(
            "B1 directory save -> listener -> snapshot @ 2000 (10 groups)",
            metricID: "audit.b1_directory_save_to_snapshot_2000",
            ceilingMs: Ceiling.b1DirectorySaveToSnapshot2000,
            runs: 7
        ) {
            toggle.toggle()
            groups[0].snippets[0].enabled = toggle
            let outcome = dirStore.saveGroups(groups)
            XCTAssertTrue(
                outcome == .saved || { if case .savedWithoutBackup = outcome { return true }; return false }(),
                "directory save must reach disk: \(outcome)"
            )
        }
        XCTAssertGreaterThan(rebuilds, 1, "listener must have fired on directory save (took \(ms) ms)")
        XCTAssertEqual(engine.matchSnapshot.snippets.count, 2_000)
        XCTAssertFalse(
            engine.lastSnippetSnapshotBuiltOnMain,
            "the waited production hop must build the matcher off the main thread"
        )
    }

    /// B6: folding newlines on a multi-megabyte clipboard, then taking 80 characters, scans the
    /// whole paste. The clipped window does not. Interleaved so load hits both sides.
    /// Release 2026-10-14, min of 5: clip window 0.01 ms vs full fold 27.91 ms. Ceiling 15 ms.
    func testB6ClipboardPreviewWindowVersusFullFold() throws {
        try BenchmarkGate.requireBenchMode()
        let text = String(repeating: "line\n", count: 400_000)
        let pair = BenchmarkGate.interleaved(rounds: 5, {
            _ = CommandPaletteCatalog.clippedClipboardPreview(text)
        }, {
            let folded = text.replacingOccurrences(of: "\n", with: " ")
            _ = folded.count > 80 ? String(folded.prefix(77)) + "…" : folded
        })
        print(String(format: "  B6 clip window %8.2f ms vs full fold %8.2f ms", pair.a, pair.b))
        BenchmarkGate.recordMetric(
            id: "audit.b6_clip_window",
            suite: "AuditBenchmarkTests",
            measuredMs: pair.a,
            ceilingMs: 15,
            label: "B6 clipboard preview clip window",
            comparisonMs: pair.b
        )
        XCTAssertLessThan(pair.a, pair.b, "clipping the window should beat folding the whole paste")
        let result = BenchmarkGate.verdict(measuredMs: pair.a, ceilingMs: 15)
        if !result.passed {
            XCTFail(String(format: "B6 clip window %.2f ms exceeds 15 ms", pair.a))
        }
    }

    /// B8: the conflict chip used to run the whole-library scan inside the per-row filter.
    /// One scan versus a per-row repeat. The once-side ceiling is the regression gate.
    /// Release 2026-10-14, min of 3: one scan 0.16 ms vs 40 scans 6.44 ms. Ceiling 50 ms.
    func testB8ConflictScanOnceVersusPerRow() throws {
        try BenchmarkGate.requireBenchMode()
        let groups = library(400)
        let pair = BenchmarkGate.interleaved(rounds: 3, {
            _ = SnippetStore.triggerConflicts(in: groups)
        }, {
            for _ in 0..<40 { _ = SnippetStore.triggerConflicts(in: groups) }
        })
        print(String(format: "  B8 one scan %8.2f ms vs 40 scans %8.2f ms", pair.a, pair.b))
        BenchmarkGate.recordMetric(
            id: "audit.b8_conflict_scan_once",
            suite: "AuditBenchmarkTests",
            measuredMs: pair.a,
            ceilingMs: 50,
            label: "B8 conflict scan once @ 400",
            comparisonMs: pair.b
        )
        XCTAssertLessThan(pair.a, pair.b)
        let result = BenchmarkGate.verdict(measuredMs: pair.a, ceilingMs: 50)
        if !result.passed {
            XCTFail(String(format: "B8 one scan %.2f ms exceeds 50 ms", pair.a))
        }
    }

    /// B11 stand-in. This is not the CGEvent tap callback. It is seven uncontended locks plus
    /// one capped ring copy, which is the shape of a no-match key after the ring rewrite.
    /// Restructuring the tap's locks is a separate card; this number says the stand-in is small.
    /// Release 2026-10-14, min of 5: 0.14 ms. Ceiling 20 ms.
    func testB11UncontendedLockAndRingStandIn() throws {
        try BenchmarkGate.requireBenchMode()
        let locks = (0..<7).map { _ in UnfairLock() }
        var ring = CharacterRingBuffer(capacity: 64)
        for character in "abcdefghijklmnopqrstuvwxyz0123456789" {
            ring.append(character)
        }
        BenchmarkGate.assertWithin(
            "B11 7 locks + ring copy x1000 (stand-in)",
            metricID: "audit.b11_lock_and_ring_1000",
            ceilingMs: 20
        ) {
            for _ in 0..<1_000 {
                for lock in locks {
                    lock.lock()
                    lock.unlock()
                }
                _ = ring.makeArray()
            }
        }
    }

    /// Real `EventTapEngine.handleTapEvent` hot path with cached `FrontmostContext`
    /// (`bundleID`, `windowTitle`, `executablePath`) and `ScopePatternMatcher` rules.
    /// Synthetic `CGEvent` keystrokes cycle through scoped candidate triggers excluded by
    /// window-title and executable-path rules so every iteration exercises the full tap
    /// callback + scope evaluation path without launching async expansion.
    func testTapCallbackScoped1000() throws {
        try BenchmarkGate.requireBenchMode()
        let engine = EventTapEngine()
        engine.typeAheadReplayPoster = { _ in }
        engine.swallowedKeyPoster = { _ in }
        engine.liveSecureInputProbe = { false }

        let targetBundle = "com.example.scoped"
        let scopedSnippets: [SnippetModel] = [
            SnippetModel(
                title: "Scoped title mismatch",
                triggerKeyword: "ab",
                replacementText: "Should not expand",
                isCaseSensitive: false,
                requireWordBoundary: false,
                includeApps: [targetBundle],
                includeWindowTitles: ["*Production Console*"]
            ),
            SnippetModel(
                title: "Scoped title regex exclude",
                triggerKeyword: "cd",
                replacementText: "Should not expand",
                isCaseSensitive: false,
                requireWordBoundary: false,
                includeApps: [targetBundle],
                excludeWindowTitleRegexes: [#"PR #\d+ \[main\]"#]
            ),
            SnippetModel(
                title: "Scoped exec exclude",
                triggerKeyword: "ef",
                replacementText: "Should not expand",
                isCaseSensitive: false,
                requireWordBoundary: false,
                includeApps: [targetBundle],
                // Executable-path scopes are regular expressions (ScopePatternMatcher compiles
                // them with LinearRegex), not globs: a glob-style "*/MacOS/ScopedApp" fails to
                // compile, is dropped, and leaves this snippet unexcluded.
                includeExecPatterns: [#"^/Applications/ScopedApp\.app/"#],
                excludeExecPatterns: [#"/MacOS/ScopedApp$"#]
            ),
            SnippetModel(
                title: "Scoped active non-matching trigger",
                triggerKeyword: ";active",
                replacementText: "Matches context but not keystroke stream",
                isCaseSensitive: false,
                requireWordBoundary: false,
                includeApps: [targetBundle],
                includeWindowTitles: ["*DevType*"],
                includeWindowTitleRegexes: [#"PR #\d+"#],
                includeExecPatterns: [#"^/Applications/ScopedApp\.app/Contents/MacOS/"#]
            )
        ]
        engine.snippets = scopedSnippets

        // Drain any async startup observers on main before staging cached frontmost context.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        engine.contextLock.lock()
        engine._frontmostContext = EventTapEngine.FrontmostContext(
            bundleID: targetBundle,
            processID: 4_242,
            executablePath: "/Applications/ScopedApp.app/Contents/MacOS/ScopedApp",
            windowTitle: "DevType — PR #42 [main]",
            isMuted: false,
            isTerminal: false
        )
        engine.contextLock.unlock()

        let pattern = Array("abcdefgh")
        let source = CGEventSource(stateID: .privateState)
        var events: [CGEvent] = []
        events.reserveCapacity(1_000)
        for index in 0..<1_000 {
            let text = String(pattern[index % pattern.count])
            let event = try XCTUnwrap(
                CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
            )
            let units = Array(text.utf16)
            units.withUnsafeBufferPointer {
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress)
            }
            events.append(event)
        }

        BenchmarkGate.assertWithin(
            "Tap callback handleTapEvent scoped x1000",
            metricID: "audit.tap_callback_scoped_1000",
            ceilingMs: Ceiling.tapCallbackScoped1000
        ) {
            engine.resetBuffer()
            let baseTimestamp = DispatchTime.now().uptimeNanoseconds
            for (index, event) in events.enumerated() {
                event.timestamp = CGEventTimestamp(baseTimestamp &+ UInt64(index) &* 1_000)
                let result = engine.handleTapEvent(type: .keyDown, event: event)
                XCTAssertNotNil(result)
            }
        }
    }

    /// Real `EventTapEngine.handleTapEvent` hot path with typed-repetition detection active.
    /// Sends 1,000 synthetic `CGEvent` keystrokes (50 distinct eligible 18-character phrases
    /// terminated alternately by `kVK_Return` and `kVK_Tab`, followed by a buffer-reset key)
    /// through an isolated `TypedRepetitionDetector` with `liveSecureInputProbe = { false }`.
    func testTapCallbackRepetition1000() throws {
        try BenchmarkGate.requireBenchMode()
        let savedEnabled = UserDefaults.standard.object(forKey: TypedRepetitionPreferences.enabledKey)
        let savedConsent = UserDefaults.standard.object(forKey: TypedRepetitionPreferences.consentKey)
        addTeardownBlock {
            if let savedEnabled {
                UserDefaults.standard.set(savedEnabled, forKey: TypedRepetitionPreferences.enabledKey)
            } else {
                UserDefaults.standard.removeObject(forKey: TypedRepetitionPreferences.enabledKey)
            }
            if let savedConsent {
                UserDefaults.standard.set(savedConsent, forKey: TypedRepetitionPreferences.consentKey)
            } else {
                UserDefaults.standard.removeObject(forKey: TypedRepetitionPreferences.consentKey)
            }
        }
        TypedRepetitionPreferences.isEnabled = true
        TypedRepetitionPreferences.grantedConsentVersion = TypedRepetitionPreferences.currentConsentVersion
        XCTAssertTrue(TypedRepetitionPreferences.isActive)

        let engine = EventTapEngine()
        engine.typeAheadReplayPoster = { _ in }
        engine.swallowedKeyPoster = { _ in }
        engine.liveSecureInputProbe = { false }
        let detector = TypedRepetitionDetector()
        engine.repetitionDetector = detector
        engine.onRepetitionNoticed = { _ in }
        engine.snippets = []

        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        engine.contextLock.lock()
        engine._frontmostContext = EventTapEngine.FrontmostContext(
            bundleID: "com.example.repetition",
            processID: 4_243,
            executablePath: "/Applications/RepetitionApp.app/Contents/MacOS/RepetitionApp",
            windowTitle: "Repetition Benchmark",
            isMuted: false,
            isTerminal: false
        )
        engine.contextLock.unlock()

        let alphabet = Array("abcdefghijklmnopqrstuvwxyz")
        let source = CGEventSource(stateID: .privateState)
        var events: [CGEvent] = []
        events.reserveCapacity(1_000)
        for phraseIndex in 0..<50 {
            let tag = "\(alphabet[phraseIndex / 26])\(alphabet[phraseIndex % 26])"
            let phrase = "please review \(tag) x"
            for character in phrase {
                let event = try XCTUnwrap(
                    CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true)
                )
                let units = Array(String(character).utf16)
                units.withUnsafeBufferPointer {
                    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress)
                }
                events.append(event)
            }

            let isReturn = phraseIndex.isMultiple(of: 2)
            let endKeyCode = CGKeyCode(isReturn ? kVK_Return : kVK_Tab)
            let endText = isReturn ? "\r" : "\t"
            let endEvent = try XCTUnwrap(
                CGEvent(keyboardEventSource: source, virtualKey: endKeyCode, keyDown: true)
            )
            let endUnits = Array(endText.utf16)
            endUnits.withUnsafeBufferPointer {
                endEvent.keyboardSetUnicodeString(stringLength: endUnits.count, unicodeString: $0.baseAddress)
            }
            events.append(endEvent)

            let resetEvent = try XCTUnwrap(
                CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_RightArrow), keyDown: true)
            )
            events.append(resetEvent)
        }
        XCTAssertEqual(events.count, 1_000)

        BenchmarkGate.assertWithin(
            "Tap callback handleTapEvent repetition x1000",
            metricID: "audit.tap_callback_repetition_1000",
            ceilingMs: Ceiling.tapCallbackRepetition1000
        ) {
            engine.resetBuffer()
            detector.forgetAll()
            let baseTimestamp = DispatchTime.now().uptimeNanoseconds
            for (index, event) in events.enumerated() {
                event.timestamp = CGEventTimestamp(baseTimestamp &+ UInt64(index) &* 1_000)
                let result = engine.handleTapEvent(type: .keyDown, event: event)
                XCTAssertNotNil(result)
            }
        }
        XCTAssertEqual(detector.trackedPhraseCount, 50)
    }

    /// Pre-fills a fresh `TypedRepetitionDetector` to `maximumTrackedPhrases` (500) before each
    /// round, then times recording 100 additional distinct eligible phrases so every timed call
    /// exercises `normalize(_:)`, `digest(_:)`, and lock-held `evictOldestLocked()`.
    func testRepetitionDetectorEviction500() throws {
        try BenchmarkGate.requireBenchMode()
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz")
        let capacity = TypedRepetitionDetector.maximumTrackedPhrases
        let evictionBatchCount = 100
        let allPhrases = (0..<(capacity + evictionBatchCount)).map { index in
            let tag = "\(alphabet[index / 26])\(alphabet[index % 26])"
            return "please review item \(tag) today"
        }
        let seedPhrases = Array(allPhrases.prefix(capacity))
        let overflowPhrases = Array(allPhrases.suffix(evictionBatchCount))

        let warmup = 1
        let runs = 5
        var bestMs = Double.infinity
        for round in 0..<(warmup + runs) {
            let detector = TypedRepetitionDetector()
            for phrase in seedPhrases {
                _ = detector.record(phrase: phrase, bundleID: "com.example.repetition")
            }
            XCTAssertEqual(detector.trackedPhraseCount, capacity)

            let start = DispatchTime.now().uptimeNanoseconds
            for phrase in overflowPhrases {
                _ = detector.record(phrase: phrase, bundleID: "com.example.repetition")
            }
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000
            XCTAssertEqual(detector.trackedPhraseCount, capacity)
            if round >= warmup {
                bestMs = min(bestMs, elapsedMs)
            }
        }

        let label = "Repetition detector eviction @ 500 x100"
        print(String(
            format: "  %-46@ %8.2f ms (ceiling %.0f ms)",
            label as NSString, bestMs, Ceiling.repetitionDetectorEviction500
        ))
        BenchmarkGate.recordMetric(
            id: "audit.repetition_detector_eviction_500",
            suite: "AuditBenchmarkTests",
            measuredMs: bestMs,
            ceilingMs: Ceiling.repetitionDetectorEviction500,
            label: label
        )
        let result = BenchmarkGate.verdict(
            measuredMs: bestMs, ceilingMs: Ceiling.repetitionDetectorEviction500
        )
        if !result.passed {
            XCTFail(String(
                format: "%@: min-of-%d %.2f ms exceeds ceiling %.0f ms",
                label, runs, bestMs, Ceiling.repetitionDetectorEviction500
            ))
        }
    }

    /// Worst-case non-matching linear scan in `RepeatedPhraseLookup.existingSnippet(for:in:)`
    /// across a 2,000-snippet library, matching the main-thread work triggered by
    /// `AppDelegate.wireRepetitionSuggestions()`.
    func testRepeatedPhraseLookup2000() throws {
        try BenchmarkGate.requireBenchMode()
        let groups = library(2_000)
        let phrase = "Please check the deployment status before merging"
        XCTAssertNil(RepeatedPhraseLookup.existingSnippet(for: phrase, in: groups))

        BenchmarkGate.assertWithin(
            "RepeatedPhraseLookup miss @ 2000",
            metricID: "audit.repeated_phrase_lookup_2000",
            ceilingMs: Ceiling.repeatedPhraseLookup2000
        ) {
            let match = RepeatedPhraseLookup.existingSnippet(for: phrase, in: groups)
            XCTAssertNil(match)
        }
    }

    /// B5: one usage dictionary per sort, against a comparator that locks once per comparison.
    /// The manager already hoists the read. This is the measured gap, not a second sort implementation.
    /// Release 2026-10-14, min of 3: hoisted 0.18 ms vs per-compare 0.31 ms. Ceiling 50 ms.
    func testB5UsageSortHoistsTheStatsRead() throws {
        try BenchmarkGate.requireBenchMode()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AuditBenchmark-usage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = SnippetStore(fileURL: directory.appendingPathComponent("library.json"))
        let snippets = library(2_000)[0].snippets
        let pair = BenchmarkGate.interleaved(rounds: 3, {
            let counts = store.usageCountsByID()
            _ = snippets.sorted { (counts[$0.id] ?? 0) > (counts[$1.id] ?? 0) }
        }, {
            _ = snippets.sorted { store.usageCount(for: $0) > store.usageCount(for: $1) }
        })
        print(String(format: "  B5 hoisted sort %8.2f ms vs per-compare %8.2f ms", pair.a, pair.b))
        BenchmarkGate.recordMetric(
            id: "audit.b5_usage_sort_hoisted",
            suite: "AuditBenchmarkTests",
            measuredMs: pair.a,
            ceilingMs: 50,
            label: "B5 hoisted usage sort @ 2000",
            comparisonMs: pair.b
        )
        XCTAssertLessThan(pair.a, pair.b)
        let result = BenchmarkGate.verdict(measuredMs: pair.a, ceilingMs: 50)
        if !result.passed {
            XCTFail(String(format: "B5 hoisted sort %.2f ms exceeds 50 ms", pair.a))
        }
    }
}
