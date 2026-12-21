import ApplicationServices
import BenchmarkTestSupport
import Foundation
import XCTest
@testable import ExpanderEngine

/// Headless release benchmarks for Tier-2 Accessibility browser URL resolution:
/// `HostCompatibilityRegistry.browserProfile(for:)`, `BrowserURLBridge.normalizeAXURLCandidate(_:)`,
/// bounded BFS traversal (`maxAXSearchDepth = 8`, `maxAXVisitedNodes = 80`) via the injectable
/// `AXURLNodeReader` seam, and `BrowserURLBridge.resolveBlocking` on Tier-2 fallback.
final class BrowserAXURLBenchmarkTests: XCTestCase {
    private enum Ceiling {
        static let hostProfileLookup10kMs: Double = 60
        static let normalizeCandidate10kMs: Double = 60
        static let bfsSynthetic80Nodes100Ms: Double = 40
        static let resolveBlockingTier2100Ms: Double = 80
    }

    private static let benchmarkSuite = "BrowserAXURLBenchmarkTests"

    private final class SyntheticAXNode {
        let role: String
        let stringAttributes: [String: String]
        let urlAttributes: [String: String]
        let elementAttributes: [String: SyntheticAXNode]
        var children: [SyntheticAXNode]

        init(
            role: String,
            stringAttributes: [String: String] = [:],
            urlAttributes: [String: String] = [:],
            elementAttributes: [String: SyntheticAXNode] = [:],
            children: [SyntheticAXNode] = []
        ) {
            self.role = role
            self.stringAttributes = stringAttributes
            self.urlAttributes = urlAttributes
            self.elementAttributes = elementAttributes
            self.children = children
        }
    }

    private struct SyntheticAXReader: BrowserURLBridge.AXURLNodeReader {
        let appNode: SyntheticAXNode

        func isProcessTrusted() -> Bool {
            true
        }

        func applicationNode(processID _: pid_t, timeout _: Float) -> SyntheticAXNode {
            appNode
        }

        func elementAttribute(
            _ attribute: CFString,
            of node: SyntheticAXNode,
            timeout _: Float
        ) -> SyntheticAXNode? {
            node.elementAttributes[attribute as String]
        }

        func stringAttribute(
            _ attribute: CFString,
            of node: SyntheticAXNode,
            timeout _: Float
        ) -> String? {
            let key = attribute as String
            if key == (kAXRoleAttribute as String) {
                return node.role
            }
            return node.stringAttributes[key]
        }

        func urlAttribute(
            _ attribute: CFString,
            of node: SyntheticAXNode,
            timeout _: Float
        ) -> String? {
            node.urlAttributes[attribute as String]
        }

        func children(of node: SyntheticAXNode, timeout _: Float) -> [SyntheticAXNode] {
            node.children
        }
    }

    /// Builds a synthetic 80-node Accessibility tree up to `maxAXSearchDepth = 8` with optional
    /// deep `AXWebArea` URL or address-bar `AXTextField` fallback.
    private static func makeSyntheticBrowserApp(
        targetWebAreaURL: String?,
        addressBarValue: String?,
        totalNodes: Int = BrowserURLBridge.maxAXVisitedNodes
    ) -> SyntheticAXNode {
        let window = SyntheticAXNode(role: "AXWindow")
        var created = 1

        // Build a linear spine down to depth 8 so BFS exercises the full depth cap.
        var spineNode = window
        for depth in 1...BrowserURLBridge.maxAXSearchDepth {
            let isLeafDepth = depth == BrowserURLBridge.maxAXSearchDepth
            let child: SyntheticAXNode
            if isLeafDepth, let targetWebAreaURL {
                child = SyntheticAXNode(
                    role: "AXWebArea",
                    urlAttributes: ["AXURL": targetWebAreaURL]
                )
            } else {
                child = SyntheticAXNode(role: "AXGroup")
            }
            spineNode.children.append(child)
            spineNode = child
            created += 1
        }

        // Attach a toolbar with an optional address-bar text field at depth 2.
        let toolbar = SyntheticAXNode(role: "AXToolbar")
        window.children.append(toolbar)
        created += 1

        if let addressBarValue {
            let addressBar = SyntheticAXNode(
                role: "AXTextField",
                stringAttributes: [
                    kAXDescriptionAttribute as String: "Search with Google or enter address",
                    kAXValueAttribute as String: addressBarValue
                ]
            )
            toolbar.children.append(addressBar)
            created += 1
        }

        // Fill remaining nodes across shallow containers so BFS reaches the 80-node cap.
        let container = SyntheticAXNode(role: "AXSplitGroup")
        window.children.append(container)
        created += 1

        var branchIndex = 0
        while created < totalNodes {
            let group = SyntheticAXNode(role: "AXGroup")
            container.children.append(group)
            created += 1
            for childIndex in 0..<4 where created < totalNodes {
                let filler = SyntheticAXNode(
                    role: childIndex == 0 ? "AXTextField" : "AXStaticText",
                    stringAttributes: [
                        kAXTitleAttribute as String: "Panel \(branchIndex)-\(childIndex)",
                        kAXValueAttribute as String: "Non-URL content \(branchIndex)"
                    ]
                )
                group.children.append(filler)
                created += 1
            }
            branchIndex += 1
        }

        return SyntheticAXNode(
            role: "AXApplication",
            elementAttributes: [
                kAXFocusedWindowAttribute as String: window
            ],
            children: [window]
        )
    }

    func testHostCompatibilityBrowserProfileLookup10k() throws {
        try BenchmarkGate.requireBenchMode()
        let bundleIDs: [String] = [
            "com.apple.Safari",
            "com.google.Chrome",
            "company.thebrowser.Browser",
            "org.mozilla.firefox",
            "app.zen-browser.zen",
            "com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan",
            "com.apple.Safari.WebApp.12345678-ABCD-1234-ABCD-1234567890AB",
            "com.microsoft.VSCode",
            "com.apple.TextEdit",
            "com.unknown.UnconfiguredApp"
        ]

        var matchedCount = 0
        BenchmarkGate.assertWithin(
            "HostCompatibilityRegistry.browserProfile x10k",
            metricID: "browser_ax_url.host_profile_lookup_10k",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.hostProfileLookup10kMs
        ) {
            var localMatches = 0
            for index in 0..<10_000 where HostCompatibilityRegistry.browserProfile(for: bundleIDs[index % bundleIDs.count]) != nil {
                localMatches += 1
            }
            matchedCount = localMatches
        }

        XCTAssertEqual(matchedCount, 7_000)
    }

    func testNormalizeAXURLCandidate10k() throws {
        try BenchmarkGate.requireBenchMode()
        let candidates: [String?] = [
            "https://github.com/bharathvbcr/DevType/pulls",
            "http://localhost:3000/dashboard?tab=metrics",
            "file:///Users/dev/Documents/spec.md",
            "mail.google.com/mail/u/0/#inbox",
            "docs.swift.org/swift-book/documentation/the-swift-programming-language",
            "localhost:8080/health",
            "   https://example.com/trimmed   ",
            "javascript:alert(1)",
            "not a url with spaces",
            ""
        ]

        var normalizedCount = 0
        BenchmarkGate.assertWithin(
            "BrowserURLBridge.normalizeAXURLCandidate x10k",
            metricID: "browser_ax_url.normalize_candidate_10k",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.normalizeCandidate10kMs
        ) {
            var localCount = 0
            for index in 0..<10_000 where BrowserURLBridge.normalizeAXURLCandidate(candidates[index % candidates.count]) != nil {
                localCount += 1
            }
            normalizedCount = localCount
        }

        XCTAssertEqual(normalizedCount, 7_000)
    }

    func testBoundedAXBFSSynthetic80NodeTrees100() throws {
        try BenchmarkGate.requireBenchMode()
        let webAreaReader = SyntheticAXReader(
            appNode: Self.makeSyntheticBrowserApp(
                targetWebAreaURL: "https://github.com/bharathvbcr/DevType",
                addressBarValue: nil,
                totalNodes: BrowserURLBridge.maxAXVisitedNodes
            )
        )
        let addressBarReader = SyntheticAXReader(
            appNode: Self.makeSyntheticBrowserApp(
                targetWebAreaURL: nil,
                addressBarValue: "mail.google.com/mail/u/0",
                totalNodes: BrowserURLBridge.maxAXVisitedNodes
            )
        )
        let capMissReader = SyntheticAXReader(
            appNode: Self.makeSyntheticBrowserApp(
                targetWebAreaURL: nil,
                addressBarValue: nil,
                totalNodes: BrowserURLBridge.maxAXVisitedNodes + 20
            )
        )

        // Pre-verify all three real BFS outcomes before timing.
        XCTAssertEqual(
            BrowserURLBridge.queryAXActiveURL(processID: 4_201, timeout: 0.25, reader: webAreaReader),
            .url("https://github.com/bharathvbcr/DevType")
        )
        XCTAssertEqual(
            BrowserURLBridge.queryAXActiveURL(processID: 4_202, timeout: 0.25, reader: addressBarReader),
            .url("https://mail.google.com/mail/u/0")
        )
        XCTAssertEqual(
            BrowserURLBridge.queryAXActiveURL(processID: 4_203, timeout: 0.25, reader: capMissReader),
            .noActiveTab
        )

        var resolvedHits = 0
        BenchmarkGate.assertWithin(
            "BrowserURLBridge bounded AX BFS (80 nodes) x100",
            metricID: "browser_ax_url.bfs_synthetic_80_nodes_100",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.bfsSynthetic80Nodes100Ms
        ) {
            var hits = 0
            for index in 0..<100 {
                let reader: SyntheticAXReader
                switch index % 3 {
                case 0:
                    reader = webAreaReader
                case 1:
                    reader = addressBarReader
                default:
                    reader = capMissReader
                }
                if BrowserURLBridge.queryAXActiveURL(
                    processID: pid_t(4_200 + index),
                    timeout: BrowserURLBridge.defaultQueryTimeout,
                    reader: reader
                ).resolvedURL != nil {
                    hits += 1
                }
            }
            resolvedHits = hits
        }

        XCTAssertEqual(resolvedHits, 67)
    }

    func testResolveBlockingTier2Fallback100() throws {
        try BenchmarkGate.requireBenchMode()
        let reader = SyntheticAXReader(
            appNode: Self.makeSyntheticBrowserApp(
                targetWebAreaURL: nil,
                addressBarValue: "docs.devtype.dev/benchmarks/tier2",
                totalNodes: BrowserURLBridge.maxAXVisitedNodes
            )
        )
        let bridge = BrowserURLBridge(
            axURLResolver: { pid, timeout in
                BrowserURLBridge.queryAXActiveURL(processID: pid, timeout: timeout, reader: reader)
            }
        )
        let tier2Bundles = [
            "org.mozilla.firefox",
            "app.zen-browser.zen",
            "com.google.Chrome.app.kjgfgldnnfoeklkmfkjfagphfepbbdan"
        ]

        var resolvedCount = 0
        BenchmarkGate.assertWithin(
            "BrowserURLBridge.resolveBlocking Tier-2 AX x100",
            metricID: "browser_ax_url.resolve_blocking_tier2_100",
            suite: Self.benchmarkSuite,
            ceilingMs: Ceiling.resolveBlockingTier2100Ms
        ) {
            bridge.invalidateAll()
            var count = 0
            for index in 0..<100 {
                let key = BrowserURLCacheKey(processID: pid_t(5_000 + index), windowTitle: "Tab \(index)")
                let bundleID = tier2Bundles[index % tier2Bundles.count]
                if bridge.resolveBlocking(key: key, bundleID: bundleID)
                    == .url("https://docs.devtype.dev/benchmarks/tier2") {
                    count += 1
                }
            }
            resolvedCount = count
        }

        XCTAssertEqual(resolvedCount, 100)
    }
}
