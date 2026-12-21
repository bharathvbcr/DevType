import CoreGraphics
import Foundation
import XCTest
@testable import ExpanderEngine
@testable import InjectionTestSupport

final class ContextMacrosTests: XCTestCase {

    private var sampleSnapshot: ExpansionContextSnapshot {
        ExpansionContextSnapshot(
            browserURL: "https://github.com/bharathvbcr/DevType/issues/42?tab=comments#top",
            appName: "Safari",
            appBundleID: "com.apple.Safari",
            windowTitle: "Issue #42 — DevType",
            userFullName: "Ada Lovelace",
            userShortName: "ada"
        )
    }

    // MARK: - Parsing & Rendering

    func testMustacheAndPercentContextMacrosExpandAccurately() {
        let env = MacroEnvironment(contextSnapshot: sampleSnapshot)

        let mustacheTemplate = [
            "url={{url}}",
            "host={{url:host}}",
            "path={{url:path}}",
            "app={{app}}",
            "id={{app_id}}",
            "win={{window}}",
            "user={{user}}",
            "short={{username}}"
        ].joined(separator: " | ")

        let mustacheResult = MacroRenderer.expand(
            content: mustacheTemplate,
            clipboardText: "",
            environment: env
        )
        XCTAssertNil(mustacheResult.failure)
        XCTAssertEqual(
            mustacheResult.text,
            "url=https://github.com/bharathvbcr/DevType/issues/42?tab=comments#top"
                + " | host=github.com"
                + " | path=/bharathvbcr/DevType/issues/42"
                + " | app=Safari"
                + " | id=com.apple.Safari"
                + " | win=Issue #42 — DevType"
                + " | user=Ada Lovelace"
                + " | short=ada"
        )
        XCTAssertFalse(mustacheResult.literalRanges.isEmpty)

        let percentTemplate = [
            "url=%url%",
            "host=%url:host%",
            "path=%url:path%",
            "app=%app%",
            "id=%app_id%",
            "win=%window%",
            "user=%user%",
            "short=%username%"
        ].joined(separator: " | ")

        let percentResult = MacroRenderer.expand(
            content: percentTemplate,
            clipboardText: "",
            environment: env
        )
        XCTAssertNil(percentResult.failure)
        XCTAssertEqual(percentResult.text, mustacheResult.text)
        XCTAssertFalse(percentResult.literalRanges.isEmpty)
    }

    func testContextMacrosDegradeSafelyToEmptyStringWhenUnavailable() {
        let emptyEnv = MacroEnvironment(contextSnapshot: .empty)
        let result = MacroRenderer.expand(
            content: "[{{url}}|{{url:host}}|{{url:path}}|{{app}}|{{app_id}}|{{window}}|{{user}}|{{username}}]",
            clipboardText: "",
            environment: emptyEnv
        )
        XCTAssertNil(result.failure)
        XCTAssertEqual(result.text, "[|||||||]")

        let percentResult = MacroRenderer.expand(
            content: "[%url%|%url:host%|%url:path%|%app%|%app_id%|%window%|%user%|%username%]",
            clipboardText: "",
            environment: emptyEnv
        )
        XCTAssertNil(percentResult.failure)
        XCTAssertEqual(percentResult.text, "[|||||||]")
    }

    func testContextMacrosAreMarkedLiteralForCasePropagation() {
        let env = MacroEnvironment(contextSnapshot: sampleSnapshot)
        let result = MacroRenderer.expand(
            content: "filed from {{app}} ({{app_id}}) at {{url:host}}",
            clipboardText: "",
            environment: env,
            caseShape: .allUpper
        )
        XCTAssertNil(result.failure)
        // Template words are uppercased by caseShape; substituted context values stay literal.
        XCTAssertEqual(result.text, "FILED FROM Safari (com.apple.Safari) AT github.com")
    }

    func testContextMacrosEvaluateInsideFillInDefaultValues() {
        let env = MacroEnvironment(contextSnapshot: sampleSnapshot)
        let context = MacroRenderContext(clipboardText: "", environment: env)

        XCTAssertTrue(MacroRenderer.containsDynamicDefault("{{url}}"))
        XCTAssertTrue(MacroRenderer.containsDynamicDefault("{{url:host}}"))
        XCTAssertTrue(MacroRenderer.containsDynamicDefault("{{url:path}}"))
        XCTAssertTrue(MacroRenderer.containsDynamicDefault("{{app}}"))
        XCTAssertTrue(MacroRenderer.containsDynamicDefault("{{app_id}}"))
        XCTAssertTrue(MacroRenderer.containsDynamicDefault("{{window}}"))
        XCTAssertTrue(MacroRenderer.containsDynamicDefault("{{user}}"))
        XCTAssertTrue(MacroRenderer.containsDynamicDefault("{{username}}"))
        XCTAssertTrue(MacroRenderer.containsDynamicDefault("%url%"))
        XCTAssertTrue(MacroRenderer.containsDynamicDefault("%app%"))
        XCTAssertTrue(MacroRenderer.containsDynamicDefault("%app_id%"))
        XCTAssertTrue(MacroRenderer.containsDynamicDefault("%window%"))
        XCTAssertTrue(MacroRenderer.containsDynamicDefault("%user%"))
        XCTAssertTrue(MacroRenderer.containsDynamicDefault("%username%"))

        XCTAssertEqual(
            MacroRenderer.evaluateDefaultValue("{{url}}", context: context),
            "https://github.com/bharathvbcr/DevType/issues/42?tab=comments#top"
        )
        XCTAssertEqual(
            MacroRenderer.evaluateDefaultValue("{{url:host}}{{url:path}}", context: context),
            "github.com/bharathvbcr/DevType/issues/42"
        )
        XCTAssertEqual(
            MacroRenderer.evaluateDefaultValue("{{app}} ({{app_id}}) - {{window}}", context: context),
            "Safari (com.apple.Safari) - Issue #42 — DevType"
        )
        XCTAssertEqual(
            MacroRenderer.evaluateDefaultValue("{{user}} (@{{username}})", context: context),
            "Ada Lovelace (@ada)"
        )
        XCTAssertEqual(
            MacroRenderer.evaluateDefaultValue("%url:host% | %app% | %username%", context: context),
            "github.com | Safari | ada"
        )
    }

    func testMustacheTagParserRecognizesContextTagsAndRejectsUnknownURLSpecs() {
        XCTAssertEqual(MustacheTagParser.parse(body: "url"), .url(spec: nil))
        XCTAssertEqual(MustacheTagParser.parse(body: "url:host"), .url(spec: "host"))
        XCTAssertEqual(MustacheTagParser.parse(body: "url:path"), .url(spec: "path"))
        XCTAssertEqual(MustacheTagParser.parse(body: "url:query"), .unknown(name: "url", spec: "query"))
        XCTAssertEqual(MustacheTagParser.parse(body: "app"), .app)
        XCTAssertEqual(MustacheTagParser.parse(body: "app_id"), .appID)
        XCTAssertEqual(MustacheTagParser.parse(body: "window"), .window)
        XCTAssertEqual(MustacheTagParser.parse(body: "user"), .user)
        XCTAssertEqual(MustacheTagParser.parse(body: "username"), .username)
        // Regex capture takes precedence over bare tag names.
        XCTAssertEqual(MustacheTagParser.parse(body: "url", captureNames: ["url"]), .capture(name: "url"))
    }

    func testReferencesBrowserURLDetectsURLMacrosAndIgnoresNonURLTemplates() {
        XCTAssertTrue(MacroRenderer.referencesBrowserURL(inResolvedContent: "Link: {{url}}"))
        XCTAssertTrue(MacroRenderer.referencesBrowserURL(inResolvedContent: "Host: {{url:host}}"))
        XCTAssertTrue(MacroRenderer.referencesBrowserURL(inResolvedContent: "Path: {{url:path}}"))
        XCTAssertTrue(MacroRenderer.referencesBrowserURL(inResolvedContent: "Link: %url%"))
        XCTAssertTrue(MacroRenderer.referencesBrowserURL(inResolvedContent: "Host: %url:host%"))
        XCTAssertTrue(MacroRenderer.referencesBrowserURL(inResolvedContent: "Path: %url:path%"))
        XCTAssertTrue(
            MacroRenderer.referencesBrowserURL(inResolvedContent: "Bug: %filltext:name=URL:default={{url}}%")
        )
        XCTAssertFalse(MacroRenderer.referencesBrowserURL(inResolvedContent: "App: {{app}} {{window}} {{user}}"))
        XCTAssertFalse(MacroRenderer.referencesBrowserURL(inResolvedContent: "Invalid: {{url:bogus}}"))
        XCTAssertFalse(
            MacroRenderer.referencesBrowserURL(
                inResolvedContent: "Captured: {{url}}",
                captures: ["url": "custom"]
            )
        )
    }

    // MARK: - Typinator Import Parity

    func testTypinatorURLPlaceholderTranslatesWithExactConfidence() {
        let adapted = DynamicPlaceholderAdapter.adapt(
            "Found bug on {url} — details: {?Summary}",
            dialect: .typinator
        )
        XCTAssertEqual(adapted.text, "Found bug on {{url}} — details: %filltext:name=Summary%")
        XCTAssertFalse(adapted.hasUnadaptedDynamicPlaceholder)
        let urlNode = adapted.nodes.first { $0.rawToken == "{url}" }
        XCTAssertEqual(urlNode?.kind, .url)
        XCTAssertEqual(urlNode?.confidence, .exact)
        XCTAssertEqual(urlNode?.replacement, "{{url}}")
    }

    func testOutOfScopeTypinatorPlaceholdersRemainUnsupported() {
        let adapted = DynamicPlaceholderAdapter.adapt(
            "{file} {mouse} {delay} {if}",
            dialect: .typinator
        )
        XCTAssertTrue(adapted.hasUnadaptedDynamicPlaceholder)
        XCTAssertEqual(adapted.nodes.filter { $0.confidence == .unsupported }.count, 4)
    }

    // MARK: - SpeechMacroRenderer & PaletteMacros

    func testSpeechMacroRendererSpeaksContextPlaceholdersWithoutSideEffects() {
        let renderer = SpeechMacroRenderer(labels: SpeechMacroRenderer.Labels())
        let mustacheSpoken = renderer.render(
            "{{url}} {{url:host}} {{url:path}} {{app}} {{app_id}} {{window}} {{user}} {{username}}"
        )
        XCTAssertEqual(
            mustacheSpoken,
            "URL URL URL application application identifier window title user name username"
        )

        let percentSpoken = renderer.render(
            "%url% %url:host% %url:path% %app% %app_id% %window% %user% %username%"
        )
        XCTAssertEqual(percentSpoken, mustacheSpoken)
    }

    func testPaletteMacrosExposeContextEntriesWithLiveExamples() throws {
        let contextMacros = CommandPaletteCatalog.macros(in: .context)
        XCTAssertFalse(contextMacros.isEmpty)

        let urlDescriptor = try XCTUnwrap(contextMacros.first { $0.id == "context.url" })
        XCTAssertEqual(urlDescriptor.token, "{{url}}")
        XCTAssertTrue(urlDescriptor.example.hasPrefix("https://"))

        let hostDescriptor = try XCTUnwrap(contextMacros.first { $0.id == "context.urlHost" })
        XCTAssertEqual(hostDescriptor.token, "{{url:host}}")
        XCTAssertEqual(hostDescriptor.example, "github.com")

        let appDescriptor = try XCTUnwrap(contextMacros.first { $0.id == "context.app" })
        XCTAssertEqual(appDescriptor.token, "{{app}}")
        XCTAssertEqual(appDescriptor.example, "Safari")
    }

    // MARK: - EventTapEngine Lazy URL Resolution & Fill-In Freezing

    private func makeEngine(
        snippets: [SnippetModel],
        frontmost: EventTapEngine.FrontmostContext,
        bridge: BrowserURLBridge
    ) throws -> (harness: InjectionHarness, engine: EventTapEngine) {
        let harness = try InjectionHarness()
        harness.frontmostBundleID = frontmost.bundleID ?? "com.apple.Safari"
        harness.page.values[harness.page.key(harness.field)] = ""
        harness.page.selections[harness.page.key(harness.field)] = NSRange(location: 0, length: 0)

        let engine = EventTapEngine()
        engine.pipeline = harness.pipeline
        engine.snippets = snippets
        engine.browserURLBridge = bridge
        engine.typeAheadReplayPoster = { _ in }
        engine.swallowedKeyPoster = { _ in }
        engine.liveSecureInputProbe = { [weak harness] in harness?.secureInput ?? false }

        var env = EventTapEngine.ExpansionEnvironment()
        env.permissionSnapshot = { [weak harness] in
            PermissionSnapshot(
                canListenTap: true,
                canUseAX: harness?.trusted ?? false,
                canPostEvents: harness?.canPostEvents ?? false
            )
        }
        env.queryFocusedElement = { [weak harness] _ in
            guard let focused = harness?.page.focused else { return .missing }
            return .available(focused)
        }
        env.evaluateExpandGate = { [weak harness] canUseAX, _, focus in
            let allowed = canUseAX && harness?.trusted == true
            let reason = allowed ? "ok" : "blocked"
            let snapshot = DiagnosticReport.ExpandGateSnapshot(
                canUseAX: canUseAX,
                axTrusted: harness?.trusted ?? false,
                focusedAvailable: focus.element != nil,
                isSecureField: false,
                hasIMEMarkedText: false,
                shouldBlockExpand: !allowed,
                blockReason: reason,
                focusedRole: focus.element.flatMap { harness?.page.roles[harness?.page.key($0) ?? ""] }
            )
            return AXContextChecker.ExpandGateDecision(
                shouldBlock: !allowed,
                reason: reason,
                snapshot: snapshot,
                focus: focus
            )
        }
        env.secureInputActive = { [weak harness] in harness?.secureInput ?? false }
        env.clipboardString = { "CLIP" }
        env.frontmostPID = { [weak harness] in harness?.frontmostPID }
        env.isFrontmostShellLikeContext = { _ in false }
        env.expansionContextSnapshot = { cachedFrontmost, resolvedBrowserURL in
            ExpansionContextSnapshot(
                browserURL: resolvedBrowserURL ?? cachedFrontmost.browserURL,
                appName: cachedFrontmost.appName,
                appBundleID: cachedFrontmost.bundleID,
                windowTitle: cachedFrontmost.windowTitle,
                userFullName: "Ada Lovelace",
                userShortName: "ada"
            )
        }
        env.focusRetry = AXSettleRetry(
            isMainThread: { true },
            sleep: { _ in },
            scheduleOnMain: { _, work in work() }
        )
        env.telemetry = harness.telemetry
        env.recordInjectOutcome = { _, _, _ in }
        engine.expansionEnvironment = env

        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        var seededFrontmost = frontmost
        seededFrontmost.processID = harness.frontmostPID
        engine.setFrontmostContextForTesting(seededFrontmost)

        return (harness, engine)
    }

    private func typeTrigger(
        _ trigger: String,
        into engine: EventTapEngine,
        harness: InjectionHarness,
        timeout: TimeInterval = 5.0
    ) {
        harness.page.values[harness.page.key(harness.field)] = ""
        harness.page.selections[harness.page.key(harness.field)] = NSRange(location: 0, length: 0)
        engine.resetBuffer()

        var completed = false
        let previous = engine.onExpansionSucceeded
        engine.onExpansionSucceeded = { _ in completed = true }
        defer { engine.onExpansionSucceeded = previous }

        for character in trigger {
            let text = String(character)
            let source = CGEventSource(stateID: .privateState)
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) else {
                XCTFail("Failed to construct CGEvent")
                return
            }
            let units = Array(text.utf16)
            units.withUnsafeBufferPointer {
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress)
            }
            event.timestamp = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
            if engine.handleTapEvent(type: .keyDown, event: event) != nil {
                harness.page.insert(text, into: harness.field)
            }
        }

        let deadline = Date(timeIntervalSinceNow: timeout)
        while !completed || engine.isExpanding, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
        }
        XCTAssertTrue(completed && !engine.isExpanding, "Timed out waiting for trigger \(trigger)")
    }

    func testEventTapEngineResolvesBrowserURLLazilyOnlyWhenReferencedAndUncached() throws {
        var bridgeQueryCount = 0
        // PR #520 resolves every browser over Accessibility; Apple Events must stay unused.
        let bridge = BrowserURLBridge(
            queryExecutor: { _ in
                XCTFail("Snippet-scoped URL lookup must not send Apple Events")
                return .noActiveTab
            },
            axURLResolver: { processID, _ in
                bridgeQueryCount += 1
                XCTAssertGreaterThan(processID, 0)
                return .url("https://bugs.example.com/issues/77")
            }
        )

        let appOnlySnippet = SnippetModel(
            title: "App Only",
            triggerKeyword: ";app",
            replacementText: "App={{app}} ({{app_id}}) Win={{window}} User={{username}}",
            delimiterModeOverride: .immediate
        )
        let urlSnippet = SnippetModel(
            title: "URL Bug",
            triggerKeyword: ";url",
            replacementText: "URL={{url}} Host={{url:host}}",
            delimiterModeOverride: .immediate
        )

        let frontmost = EventTapEngine.FrontmostContext(
            bundleID: "com.apple.Safari",
            appName: "Safari",
            windowTitle: "Issue 77",
            browserURL: nil
        )
        let (harness, engine) = try makeEngine(
            snippets: [appOnlySnippet, urlSnippet],
            frontmost: frontmost,
            bridge: bridge
        )

        // 1. Non-URL snippet must perform zero BrowserURLBridge queries.
        typeTrigger(";app", into: engine, harness: harness)
        XCTAssertEqual(bridgeQueryCount, 0)
        XCTAssertEqual(
            harness.page.values[harness.page.key(harness.field)],
            "App=Safari (com.apple.Safari) Win=Issue 77 User=ada"
        )

        // 2. Cold URL snippet triggers lazy resolveBlocking once.
        typeTrigger(";url", into: engine, harness: harness)
        XCTAssertEqual(bridgeQueryCount, 1)
        XCTAssertEqual(
            harness.page.values[harness.page.key(harness.field)],
            "URL=https://bugs.example.com/issues/77 Host=bugs.example.com"
        )

        // 3. Subsequent URL snippet reuses cached FrontmostContext.browserURL with zero extra queries.
        typeTrigger(";url", into: engine, harness: harness)
        XCTAssertEqual(bridgeQueryCount, 1)
        XCTAssertEqual(
            harness.page.values[harness.page.key(harness.field)],
            "URL=https://bugs.example.com/issues/77 Host=bugs.example.com"
        )
    }

    func testEventTapEngineFillInRetainsFrozenContextAfterFocusMovesToPanel() throws {
        var bridgeQueryCount = 0
        let bridge = BrowserURLBridge(
            queryExecutor: { _ in
                XCTFail("Snippet-scoped URL lookup must not send Apple Events")
                return .noActiveTab
            },
            axURLResolver: { _, _ in
                bridgeQueryCount += 1
                return .url("https://tracker.example.com/tickets/99")
            }
        )

        let bugSnippet = SnippetModel(
            title: "Bug Report",
            triggerKeyword: ";bug",
            replacementText: "[{{app}}] %filltext:name=Title:default={{window}}% — {{url}}",
            delimiterModeOverride: .immediate
        )
        let initialFrontmost = EventTapEngine.FrontmostContext(
            bundleID: "com.apple.Safari",
            appName: "Safari",
            windowTitle: "Ticket 99",
            browserURL: nil
        )
        let (harness, engine) = try makeEngine(
            snippets: [bugSnippet],
            frontmost: initialFrontmost,
            bridge: bridge
        )

        var presentedFields: [FillField] = []
        var previewAfterFocusShift: String?
        var panelPresented = false

        engine.presentFillIn = { _, fields, preview, completion in
            presentedFields = fields
            panelPresented = true
            // Simulate focus shifting to the DevType fill-in panel while open.
            engine.setFrontmostContextForTesting(
                EventTapEngine.FrontmostContext(
                    bundleID: "dev.devtype.DevType",
                    appName: "DevType",
                    windowTitle: "Fill-In Panel",
                    browserURL: "https://wrong.example.com"
                )
            )
            previewAfterFocusShift = preview([0: "Login crash"]).text
            completion(nil)
        }

        harness.page.values[harness.page.key(harness.field)] = ""
        harness.page.selections[harness.page.key(harness.field)] = NSRange(location: 0, length: 0)
        engine.resetBuffer()

        for character in ";bug" {
            let text = String(character)
            let source = CGEventSource(stateID: .privateState)
            let event = try XCTUnwrap(CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true))
            let units = Array(text.utf16)
            units.withUnsafeBufferPointer {
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress)
            }
            event.timestamp = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
            if engine.handleTapEvent(type: .keyDown, event: event) != nil {
                harness.page.insert(text, into: harness.field)
            }
        }

        let deadline = Date(timeIntervalSinceNow: 5.0)
        while !panelPresented, Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.005))
        }

        XCTAssertTrue(panelPresented)
        XCTAssertEqual(bridgeQueryCount, 1)
        XCTAssertEqual(presentedFields.first?.defaultValue, "Ticket 99")
        XCTAssertEqual(
            previewAfterFocusShift,
            "[Safari] Login crash — https://tracker.example.com/tickets/99"
        )
    }
}
