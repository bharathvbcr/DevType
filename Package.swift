// swift-tools-version: 5.9
import Foundation
import PackageDescription

// When `DEVTYPE_BENCH_ONLY=1` is set by `Scripts/run-benchmarks.sh`, omit unit test targets
// that depend on `#if DEBUG` hooks so release benchmarks compile pure release binaries
// without `-Xswiftc -DDEBUG`.
let benchmarkOnly = ProcessInfo.processInfo.environment["DEVTYPE_BENCH_ONLY"] == "1"

let nonBenchmarkTestTargets: [Target] = benchmarkOnly ? [] : [
    .testTarget(
        name: "ExpanderEngineTests",
        dependencies: [
            "ExpanderEngine",
            "LocalLLMWorkerXPC",
            .product(name: "LocalLLMRuntime", package: "LocalLLMRuntime"),
            "BenchmarkTestSupport",
            "InjectionTestSupport",
            "SourceTreeTestSupport",
            "TestWindowShield"
        ],
        resources: [
            .copy("Fixtures")
        ]
    ),
    // ObjC-only: SwiftPM rejects mixed-language targets, and a Swift
    // NSWindow subclass that raises aborts before `@catch` can run.
    // The class name stays `DevTypeSafetyTestsRaisingWindow` so the
    // DevTypeSafetyTests filter selects it.
    .testTarget(
        name: "DevTypeSafetyOrderFrontTests",
        dependencies: ["DevTypeSafety", "TestWindowShield"]
    ),
    .testTarget(
        name: "DevTypeAppTests",
        dependencies: ["DevTypeAppCore", "SourceTreeTestSupport", "TestWindowShield"]
    ),
    .testTarget(
        name: "SafariHarnessCoreTests",
        dependencies: ["SafariHarnessCore", "SourceTreeTestSupport", "TestWindowShield"]
    ),
    .testTarget(
        name: "BaselineBenchCoreTests",
        dependencies: ["BaselineBenchCore", "VoiceEvalCore", "TestWindowShield"]
    ),
    .testTarget(
        name: "DevTypeMacrodTests",
        dependencies: ["DevTypeMacrodCore", "ExpanderEngine", "TestWindowShield"]
    ),
    .testTarget(
        name: "DevTypeCLITests",
        dependencies: ["DevTypeCLI", "TestWindowShield"]
    ),
    .testTarget(
        name: "AIEvalCoreTests",
        dependencies: ["AIEvalCore", "ExpanderEngine", "TestWindowShield"]
    ),
    .testTarget(
        name: "MarkdownEvalCoreTests",
        dependencies: ["MarkdownEvalCore", "ExpanderEngine", "TestWindowShield"]
    ),
    .testTarget(
        name: "ResourceSoakCoreTests",
        dependencies: ["ResourceSoakCore", "ExpanderEngine", "TestWindowShield"]
    ),
    .testTarget(
        name: "VoiceEvalCoreTests",
        dependencies: ["VoiceEvalCore", "ExpanderEngine", "TestWindowShield"]
    )
]

let package = Package(
    name: "DevType",
    // Required by SwiftPM once a target carries .lproj resources (ExpanderEngine's string tables).
    defaultLocalization: "en",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(
            name: "DevType",
            targets: ["DevTypeApp"]
        ),
        // Agent and script command. The binary is `devtype-cli`, not `devtype`:
        // packaging searches for a path ending in `DevType`, and the volume is
        // case-insensitive.
        .executable(
            name: "devtype-cli",
            targets: ["DevTypeCLIApp"]
        ),
        // Optional external local macro provider daemon. Isolated from DevType.app
        // so the keystroke-monitoring app never spawns child processes.
        .executable(
            name: "devtype-macrod",
            targets: ["DevTypeMacrodApp"]
        ),
        // Isolated offline XPC worker hosting LlamaCppLocalLLMRuntime so GGUF weights
        // never reside in DevType's main menu-bar process.
        .executable(
            name: "DevTypeLLMWorker",
            targets: ["DevTypeLLMWorker"]
        ),
        .library(
            name: "ExpanderEngine",
            targets: ["ExpanderEngine"]
        )
    ],
    dependencies: [
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.1.0"),
        .package(url: "https://github.com/apple/swift-markdown.git", "0.6.0"..<"0.7.0"),
        .package(path: "Packages/LocalLLMRuntime")
    ],
    targets: [
        .binaryTarget(
            name: "whisper",
            url: "https://github.com/ggml-org/whisper.cpp/releases/download/v1.9.2/whisper-v1.9.2-xcframework.zip",
            checksum: "af74fed13ea7f2d5ca2a39d9f58ec177713fafd7cab63aef4e27b79f3ceca80b"
        ),
        // Shared XPC protocol, worker service handler, and NSXPCConnection client adapter
        // isolating libllama.dylib and GGUF weight allocations from DevType's main process.
        .target(
            name: "LocalLLMWorkerXPC",
            dependencies: [
                .product(name: "LocalLLMRuntime", package: "LocalLLMRuntime")
            ]
        ),
        // Standalone macOS XPC service executable bundled under
        // DevType.app/Contents/XPCServices/com.devtype.llm-worker.xpc.
        // The worker is its own process, so it needs its own route to the app's
        // Contents/Frameworks (llama.framework): four levels up from
        // Contents/XPCServices/<service>.xpc/Contents/MacOS. Set at link time because the
        // linked binary has no room for install_name_tool to add it.
        .executableTarget(
            name: "DevTypeLLMWorker",
            dependencies: ["LocalLLMWorkerXPC"],
            linkerSettings: [
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../../../../Frameworks"])
            ]
        ),

        // Note: The pinned `llama` xcframework binaryTarget is declared in
        // `Packages/LocalLLMRuntime/Package.swift` and linked transitively through the
        // `LocalLLMRuntime` product below (SwiftPM forbids duplicate binary target names).
        .target(
            name: "ExpanderEngine",
            dependencies: [
                .product(name: "Yams", package: "Yams"),
                .product(name: "Markdown", package: "swift-markdown"),
                .product(name: "LocalLLMRuntime", package: "LocalLLMRuntime"),
                "LocalLLMWorkerXPC",
                // Only for the legacy-keychain trampolines: Swift cannot suppress a
                // per-call deprecation warning and ObjC can. See DevTypeSafety.h.
                "DevTypeSafety",
                "whisper"
            ],
            // UI string tables, one .strings file per table under <lang>.lproj. Loaded explicitly per
            // language by LocalizationTables; Scripts/package-app.sh ships the resulting bundle.
            resources: [
                .process("Localization/Resources")
            ],
            linkerSettings: [
                .linkedFramework("Accelerate"),
                .linkedFramework("AVFAudio"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("IOKit"),
                .linkedFramework("Metal"),
                .linkedFramework("Security"),
                .linkedLibrary("sqlite3")
            ]
        ),
        // ObjC-only: the `@try/@catch` trampoline Swift cannot express. See
        // Sources/DevTypeSafety/include/DevTypeSafety.h.
        .target(
            name: "DevTypeSafety",
            linkerSettings: [
                .linkedFramework("Security")
            ]
        ),
        // Every window, controller and panel. A library rather than part of the
        // executable so `DevTypeAppTests` can `@testable import` it — an
        // executableTarget cannot be imported by a test target.
        .target(
            name: "DevTypeAppCore",
            dependencies: ["ExpanderEngine", "DevTypeSafety"],
            resources: [
                .process("Resources/Colors.xcassets"),
                .copy("Resources/MarkdownPreview")
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("WebKit")
            ]
        ),
        // Entry point only (main.swift). Keeping the target name `DevTypeApp` and
        // the product name `DevType` keeps `Scripts/package-app.sh` and the bundle's
        // CFBundleExecutable unchanged.
        .executableTarget(
            name: "DevTypeApp",
            dependencies: ["DevTypeAppCore"]
        ),
        // Developer tooling, not shipped: the pure half of the live Safari harness (case table,
        // preflight, key plans, abort and focus-safety rules, verdicts, report). A library so
        // `SafariHarnessCoreTests` can import it; the executable below owns every side effect.
        .target(
            name: "SafariHarnessCore",
            dependencies: ["ExpanderEngine"],
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices")
            ]
        ),
        // `Scripts/safari-harness.sh`. Drives the installed DevType.app in a real Safari; the
        // user launches it, it never runs in CI. Not part of the app bundle.
        .executableTarget(
            name: "SafariHarness",
            dependencies: ["SafariHarnessCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon")
            ]
        ),
        // Developer and release-gate tooling, not shipped: pure logic for the macOS built-in
        // Text Replacement (`NSUserReplacementItems`) baseline benchmark (ABBA scheduler,
        // latency/delivery/RSS statistics, regression-gate thresholds, plist snapshot/restore,
        // and JSON/Markdown report rendering).
        .target(
            name: "BaselineBenchCore",
            dependencies: ["ExpanderEngine", "SafariHarnessCore", "VoiceEvalCore"]
        ),
        // `Scripts/baseline-bench.sh`. Runs interleaved ABBA HID benchmarks against macOS
        // built-in Text Replacement and macOS built-in Dictation on an isolated self-hosted
        // macOS GUI runner. Not part of the app bundle and never executed on GitHub-hosted
        // headless runners.
        .executableTarget(
            name: "BaselineBench",
            // DevTypeSafety: its AppKit surface orders its window through the ObjC catch, like
            // every other window in Sources (DevTypeSafetyTests scans them all).
            dependencies: ["BaselineBenchCore", "ExpanderEngine", "SafariHarnessCore", "VoiceEvalCore", "DevTypeSafety"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics")
            ]
        ),
        // Agent-facing command over the real library and macro renderer. A library so
        // `DevTypeCLITests` can call it without spawning the executable.
        .target(
            name: "DevTypeCLI",
            dependencies: ["ExpanderEngine"]
        ),
        .executableTarget(
            name: "DevTypeCLIApp",
            dependencies: ["DevTypeCLI"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Security")
            ]
        ),
        // Developer and CI evaluation tooling, not shipped in DevType.app: the versioned
        // 23-kind AI corpus, deterministic & structured-judge rubrics, multi-trial runner,
        // baseline regression gate, and scorecard renderers.
        .target(
            name: "AIEvalCore",
            dependencies: ["ExpanderEngine"],
            resources: [
                .copy("Resources")
            ]
        ),
        // Self-hosted Apple Silicon macOS 26 CLI harness for live Foundation Models evaluation.
        // Not part of the shipped DevType.app bundle.
        .executableTarget(
            name: "AIEvalHarness",
            dependencies: ["AIEvalCore", "ExpanderEngine", "LocalLLMWorkerXPC"]
        ),
        // Developer and CI evaluation tooling, not shipped in DevType.app: bundled CommonMark
        // 0.31.2 spec corpus, GFM extensions, Mermaid fixtures, docs/*.md corpus runner,
        // baseline regression gate, and JSON/Markdown scorecard renderers.
        .target(
            name: "MarkdownEvalCore",
            dependencies: ["ExpanderEngine"],
            resources: [
                .copy("Resources")
            ]
        ),
        // Headless CLI harness for Markdown spec conformance, docs corpus, and optional
        // WKWebView Mermaid verification in CI. Not part of the shipped DevType.app bundle.
        .executableTarget(
            name: "MarkdownEvalHarness",
            dependencies: ["MarkdownEvalCore", "ExpanderEngine", "DevTypeAppCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("WebKit")
            ]
        ),
        // Developer and CI evaluation tooling, not shipped in DevType.app: committed 16 kHz mono
        // WAV audio corpus with human-verified ground truth, pure WER/CER/span/dictionary scoring,
        // empirical noise-floor gating, and fault-injected recovery checks.
        .target(
            name: "VoiceEvalCore",
            dependencies: ["ExpanderEngine"],
            resources: [
                .copy("Resources")
            ]
        ),
        // Headless CLI harness evaluating real on-device SpeechRecognizer adapters and
        // CorrectionPipeline over the committed audio corpus. Not part of DevType.app.
        .executableTarget(
            name: "VoiceEvalHarness",
            dependencies: ["VoiceEvalCore", "ExpanderEngine"]
        ),
        // Developer and release-gate tooling, not shipped in DevType.app: pure models, CLI
        // parsing, linear leak-slope math, and proc_pid_rusage child sampling for the multi-minute
        // release-mode resource soak harness.
        .target(
            name: "ResourceSoakCore",
            dependencies: ["ExpanderEngine"]
        ),
        // `Scripts/run-resource-soak.sh`. Runs multi-minute idle timer soak, headless expansion
        // bursts, and live `whisper-server` RSS + ResourceGovernor eviction profiling.
        .executableTarget(
            name: "ResourceSoak",
            dependencies: ["ResourceSoakCore", "ExpanderEngine"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreGraphics")
            ]
        ),
        // Standalone local macro provider daemon core (testable library).
        .target(
            name: "DevTypeMacrodCore",
            dependencies: []
        ),
        .executableTarget(
            name: "DevTypeMacrodApp",
            dependencies: ["DevTypeMacrodCore"]
        ),
        // Test support, not product code: the single reader source-contract tests use so a contract
        // covers a whole `Type.swift` + `Type+*.swift` family. Test targets cannot share a file.
        .target(
            name: "SourceTreeTestSupport",
            path: "Tests/SourceTreeTestSupport"
        ),
        // Test support, not product code: shared benchmark timing, thread-CPU growth curves, and
        // structured JSON metric emission used by `DevTypeBenchmarkTests` and `ExpanderEngineTests`.
        .target(
            name: "BenchmarkTestSupport",
            path: "Tests/BenchmarkTestSupport"
        ),
        // Test support, not product code: the headless injection harness (fake AX tree, real
        // PasteboardBroker / HIDKeyPoster / EraseExecutor / TextInjectionPipeline wiring) shared by
        // `ExpanderEngineTests` and the release-clean `DevTypeBenchmarkTests`; consumers
        // `@testable import` it. `swift build` compiles every non-test target, and a release build
        // has no testability to import ExpanderEngine with, so the sources compile only in debug or
        // under `DEVTYPE_BENCH_ONLY=1` (which builds with `-enable-testing` and without `-DDEBUG`).
        .target(
            name: "InjectionTestSupport",
            dependencies: ["ExpanderEngine"],
            path: "Tests/InjectionTestSupport",
            swiftSettings: benchmarkOnly ? [.define("DEVTYPE_BENCH_ONLY")] : []
        ),
        // Test support, not product code: keeps every window a test creates transparent at the
        // WindowServer so a test run never shows windows over the person's work. ObjC because it
        // must install from a load-time constructor, before the first test. Every test target
        // depends on it; TestWindowShieldTests fails a test target that does not.
        .target(
            name: "TestWindowShield",
            path: "Tests/TestWindowShield",
            linkerSettings: [
                .linkedFramework("AppKit")
            ]
        ),
        // Dedicated release-clean benchmark target containing all `DEVTYPE_BENCH`-gated suites
        // so `Scripts/run-benchmarks.sh` builds pure release binaries without `-Xswiftc -DDEBUG`.
        .testTarget(
            name: "DevTypeBenchmarkTests",
            dependencies: [
                "ExpanderEngine",
                "DevTypeAppCore",
                "LocalLLMWorkerXPC",
                .product(name: "LocalLLMRuntime", package: "LocalLLMRuntime"),
                "BenchmarkTestSupport",
                "InjectionTestSupport",
                "SourceTreeTestSupport",
                "TestWindowShield"
            ]
        )
    ] + nonBenchmarkTestTargets
)
