import XCTest
import SourceTreeTestSupport
@testable import ExpanderEngine

// MARK: - Source-level contract audits for the app UI target
//
// Both bugs guarded here were AppKit threading / focus-ordering defects that a green
// suite could not see: they compile, they type-check, and they only misbehave at runtime
// against live AppKit state. No import — of `DevTypeAppCore` or anything else — makes a
// call-ordering rule inside a method body observable, so these tests read the source and
// assert the invariants that were violated.
//
// (The UI now lives in the `DevTypeAppCore` library, which `DevTypeAppTests` *can*
// `@testable import`. Anything expressible as a real assertion belongs there instead —
// this file is for invariants that only exist in the shape of the source.)
//
// That is a coarse instrument, so each assertion is anchored to a distinctive token rather
// than to formatting, and every failure message states the invariant instead of just the diff.

final class SourceContractTests: XCTestCase {

    func testEraseRecoveryCarriesEvidenceAndRechecksInputBeforePosting() throws {
        let pipeline = try source("Sources/ExpanderEngine/Engine/TextInjectionPipeline.swift")
        // Anchored on the flag too: both backstops must be told whether the caller can vouch
        // for the caret. Voice dictation cannot, and a vouched erase downgrades a mismatch to
        // "proceed best-effort" — which is how a moved caret came to eat the user's own text.
        let check = try XCTUnwrap(pipeline.range(
            of: "insertionPointFollowsExpectedText: eraseCaretVouched,"
        ))
        XCTAssertTrue(
            pipeline.contains("eraser.evaluateErasePrecondition(plan: erasePlan, focus: .resolved(element),"),
            "The backstop reads the element the inject resolved, not a fresh query"
        )
        let next = try XCTUnwrap(pipeline.range(of: "private func performInject("))
        let gate = String(pipeline[check.lowerBound..<next.lowerBound])
        XCTAssertTrue(gate.contains("intent: purpose.eraseIntent"), "Undo policy must survive the async precondition")
        XCTAssertTrue(gate.contains("self.canContinue(context, checkRange:"), "A stale AX retry must not erase after cancellation, input, or focus changes")
        XCTAssertTrue(
            gate.contains("phase: .beforeMutation"),
            "Erase authorization may consult AX selectedRange only for proven writers — not after Electron range flicker"
        )
        XCTAssertFalse(
            gate.contains("context.target.isCurrent(checkRange: true)"),
            "A hardcoded selection-range check refuses valid expands in hosts whose AX range lies"
        )
        let injectOnMain = try XCTUnwrap(pipeline.range(of: "private func injectOnMain("))
        let entry = String(pipeline[injectOnMain.lowerBound..<check.lowerBound])
        XCTAssertTrue(
            entry.contains("phase: .beforeMutation"),
            "The inject entry gate must use the same before-mutation policy as the pre-erase backstop"
        )
        XCTAssertEqual(
            pipeline.components(separatedBy: "phase: .beforeMutation").count - 1,
            2,
            "Inject entry and pre-erase must both consult the shared before-mutation range policy"
        )
        XCTAssertTrue(gate.contains("allowKeyReplay: false"), "Cancellation must not replay a swallowed Return into a new target")
        XCTAssertTrue(gate.contains("refuseContext: .capture("), "The refusal must retain the original expansion gate")
        XCTAssertTrue(gate.contains("decision: decision"))
        XCTAssertTrue(gate.contains("eraseCheck: eraseCheck"), "The AX/HID choice needs the actual precondition result")
        let inject = String(pipeline[next.lowerBound...])
        XCTAssertTrue(inject.contains("eraseCheck.requiresHID ||"), "Unverified coordinates must not be sent back to AX")
        XCTAssertTrue(
            inject.contains("insertionPointFollowsExpectedText: context.eraseCaretVouched"),
            "The last gate before backspaces must honour the caller's caret vouch, not assume it"
        )
        // Three erase sites: image, text, and the ordered multi-segment run (#177). Every guard
        // below is counted once per site, so a new site that drops one fails here.
        XCTAssertEqual(inject.components(separatedBy: "eraser.performGuardedErase(").count - 1, 3)
        XCTAssertEqual(inject.components(separatedBy: "canProceed: canProceed").count - 1, 3,
                       "Image, text and multi-segment erases must keep the live input/focus guard")
        XCTAssertEqual(
            inject.components(separatedBy: "postingContinue: postingContinue").count - 1, 3,
            "Image, text and multi-segment HID posts must use the during-erase continue closure"
        )
        let continueClosure = try XCTUnwrap(inject.range(of: "let postingContinue: () -> Bool = {"))
        let imageBranch = try XCTUnwrap(inject.range(of: "if context.snippet.isImageSnippet"))
        let closure = String(inject[continueClosure.lowerBound..<imageBranch.lowerBound])
        let opened = try XCTUnwrap(closure.range(of: "canContinue(context, phase: .afterMutation)"))
        let capture = try XCTUnwrap(closure.range(of: "eraseAnchor = self.eraseFieldPicture"))
        let stopWithoutAnchor = try XCTUnwrap(
            closure.range(of: "guard context.adopted.eraseAnchor != nil else { return false }")
        )
        XCTAssertLessThan(
            opened.lowerBound, capture.lowerBound,
            "After-mutation continue is decided before any snapshot, so a combo box's node flicker is not an incomplete erase"
        )
        XCTAssertLessThan(capture.lowerBound, stopWithoutAnchor.lowerBound)
        XCTAssertEqual(
            closure.components(separatedBy: "eraseAnchor = self.eraseFieldPicture").count - 1,
            2,
            "When continue fails before any snapshot, the closure still reads the element the box already accepted"
        )
        XCTAssertFalse(
            closure.contains("focusedElement()"),
            "That snapshot is the accepted element, never a fresh focus read of the replacement"
        )
        XCTAssertTrue(closure.contains("continuation: .duringErase"))
        XCTAssertEqual(
            inject.components(separatedBy: "path: \"eraseIncomplete\"").count - 1, 3,
            "A short HID post must be a distinct refuse from a field mismatch"
        )
        XCTAssertEqual(inject.components(separatedBy: "allowKeyReplay: canProceedAfterMutation()").count - 1, 3)
        XCTAssertTrue(inject.contains("if allowKeyReplay, swallowed.mustReinjectOnRefuse"))
        let eraser = try source("Sources/ExpanderEngine/Engine/EraseExecutor.swift")
        let finish = try XCTUnwrap(eraser.range(of: "func finishGuardedErase("))
        let posting = String(eraser[finish.lowerBound...])
        let contextGuard = try XCTUnwrap(posting.range(of: "guard canProceed()"))
        let post = try XCTUnwrap(posting.range(of: "hid.sendBackspacesAsync("))
        XCTAssertLessThan(contextGuard.lowerBound, post.lowerBound)
        XCTAssertTrue(
            posting.contains("shouldContinue: duringPost"),
            "In-flight HID posting uses the post-mutation continue-guard, not the pre-erase field identity check"
        )
        let hid = try source("Sources/ExpanderEngine/Engine/HIDKeyPoster.swift")
        XCTAssertTrue(
            hid.contains("completion(Self.erasePostCompleted(requested: count, posted: posted))"),
            "A completed backspace post must not be rewritten by a later continue-guard"
        )
        XCTAssertFalse(
            hid.contains("posted == count && shouldContinue()"),
            "The GitPulse refuse treated combo-box retarget during settle as an incomplete erase"
        )
    }

    /// A vouched element swap is adopted at every direct erase-continuation refusal. Dropping
    /// one of them puts the next WebKit node replacement back on `eraseContextChanged` with
    /// nothing recorded about which half moved.
    func testEraseContinuationRetargetIsWiredAtEveryDirectRefusal() throws {
        let pipeline = try source("Sources/ExpanderEngine/Engine/TextInjectionPipeline.swift")
        XCTAssertEqual(
            pipeline.components(separatedBy: "adoptVouchedContinuation(").count - 1,
            6,
            "the definition plus the pre-erase check, the pre-write closure, the during-post check, and both post-erase checks"
        )
        XCTAssertEqual(
            pipeline.components(separatedBy: "elementAfterContinue:").count - 1,
            3,
            "every erase (image, text, multi-segment) must read the element again after a continue-check that may have adopted one"
        )
        XCTAssertTrue(
            pipeline.contains("replacesSelection: replacingSelection != nil"),
            "a selection replace must stay ineligible for retarget after the selection is confirmed"
        )
        XCTAssertTrue(
            pipeline.contains("replacesSelection: replacesSelection"),
            "selectionConfirmed() must keep the replace flag"
        )
        XCTAssertTrue(
            pipeline.contains("retryOnMismatch: false"),
            "the live voucher is one reading of the element just observed; it must not sleep and re-resolve a different one"
        )
        XCTAssertEqual(
            pipeline.components(separatedBy: "roleAllowsInsertionRetarget").count - 1,
            3,
            "before the erase, after it, and at the adopt itself, a secure or non-text role is not a destination"
        )
        XCTAssertEqual(
            pipeline.components(separatedBy: "substantivePrecondition(").count - 1,
            1,
            "an empty plan's .ok is not a voucher for following a different element"
        )
        XCTAssertEqual(
            pipeline.components(separatedBy: "phase: .beforeMutation").count - 1,
            2,
            "the retarget wiring must not add a third before-mutation range gate"
        )
    }

    /// The paste asks `PasteboardBroker.Environment` rather than naming the system queries inline.
    /// That is only a refactor while the production environment answers exactly what the inline
    /// calls did. The pasteboard is a real identity check. The Post Events and Secure Input
    /// bindings cannot be: they are closures (not comparable) over system state a test can neither
    /// set nor assume (comparing `live.canPostEvents()` with `CGPreflightPostEventAccess()` is the
    /// same call twice), so they are pinned in the source that binds them. What the paste *does*
    /// with each answer is driven in `PasteGateTests`, through the same environment.
    func testLivePasteEnvironmentIsBoundToTheRealSystemQueries() throws {
        let live = PasteboardBroker.Environment.live
        XCTAssertTrue(live.pasteboard() === NSPasteboard.general, "the live paste board is the user's clipboard")
        let broker = try source("Sources/ExpanderEngine/Engine/PasteboardBroker.swift")
        XCTAssertTrue(broker.contains("var canPostEvents: () -> Bool = { CGPreflightPostEventAccess() }"))
        XCTAssertTrue(broker.contains("AXContextChecker.isSecureEventInputEnabledLive() }"))
        XCTAssertTrue(broker.contains("target.isCurrent(checkRange: checkRange, checkElement: checkElement)"))
    }

    func testPasteRefusalsLogDistinctReasonsInsteadOfACombinedPostEventsMessage() throws {
        let broker = try source("Sources/ExpanderEngine/Engine/PasteboardBroker.swift")
        let textPaste = try XCTUnwrap(broker.range(of: "expectedText: String?,"))
        let imagePaste = try XCTUnwrap(broker.range(of: "public func pasteImageViaClipboard("))
        let holdLoop = try XCTUnwrap(broker.range(of: "private func runImageHoldLoop("))
        let textBody = String(broker[textPaste.lowerBound..<imagePaste.lowerBound])
        let imageBody = String(broker[imagePaste.lowerBound..<holdLoop.lowerBound])

        for (label, body, prefix) in [
            ("text", textBody, "[Inject] paste refused"),
            ("image", imageBody, "[Inject] image paste refused"),
        ] {
            if label == "text" {
                // The text paste's identity check is `PasteboardBroker.targetIsCurrent`: still the
                // environment's `targetCurrent` and nothing else judges what is focused — a caller's
                // vouched replacement is verified through the same call, never trusted.
                let source = SourceContractTests.strippingComments(
                    try SourceTree.text("Sources/ExpanderEngine/Engine/PasteboardBroker.swift")
                )
                let judge = try SourceTree.functionBody("private func targetIsCurrent(", in: source)
                XCTAssertEqual(judge.components(separatedBy: "environment.targetCurrent(").count - 1, 2,
                               "the captured target and an offered replacement go through the one judge")
                XCTAssertFalse(body.contains("environment.targetCurrent("),
                               "text paste must not judge the target outside `targetIsCurrent`")
            }
            // Each refusal is its own sentence. The conditions themselves are driven in
            // `PasteGateTests`; what they log cannot be observed (os.Logger has no capture seam),
            // so the sentences are pinned here, in the source that writes them.
            XCTAssertTrue(body.contains("\(prefix) — cancelled or superseded"))
            XCTAssertTrue(body.contains("\(prefix) — Post Events denied at paste time"))
            XCTAssertTrue(body.contains("\(prefix) — Secure Input active at paste time"))
            XCTAssertTrue(body.contains("\(prefix) — target element or selection changed before paste"))
            if label == "text" {
                XCTAssertTrue(
                    body.contains("invalid hold timeout override"),
                    "An invalid hold window must log its own refuse, not complete .notPosted silently"
                )
            }
            XCTAssertTrue(
                body.contains("self.logCmdVNotPosted("),
                "\(label) paste must name the settle-delay Cmd+V abort instead of only restoring the trigger"
            )
            XCTAssertFalse(
                body.contains("guard shouldContinue(), CGPreflightPostEventAccess()"),
                "\(label) paste must not collapse cancellation, Post Events, Secure Input, and target checks into one guard that always logs Post Events denied"
            )
        }
    }

    func testStatusButtonUsesTheSecureInputPresentationAtTheLiveBoundary() throws {
        let app = try source("Sources/DevTypeAppCore/AppDelegate.swift")
        let body = try SourceTree.functionBody("func refreshStatusItemUI()", in: app)
        XCTAssertTrue(body.contains("AXContextChecker.isSecureEventInputEnabledLive()"),
                      "Menu refresh must re-read Secure Input rather than replay a queued sample")
        XCTAssertTrue(body.contains("StatusItemPresentation("),
                      "The status button must use the tested dynamic presentation")
        XCTAssertTrue(body.contains("presentation.apply(to: button)"))
    }

    func testCopySecretButtonOpensSecretSearchDirectly() throws {
        let app = try source("Sources/DevTypeAppCore/AppDelegate.swift")
        let setup = try SourceTree.functionBody("func setupStatusItem()", in: app)
        XCTAssertTrue(setup.contains("StatusItemInteraction("),
                      "The status button must dispatch a direct action instead of always opening its menu")
        XCTAssertTrue(setup.contains("openSecretSearch(nil)"),
                      "The direct copy action must use the existing secret-search entry point")
        XCTAssertFalse(setup.contains("statusItem?.menu ="),
                       "An attached NSStatusItem menu intercepts the button action")
        let search = try SourceTree.functionBody("func openSecretSearch(", in: app)
        XCTAssertTrue(search.contains("InlineSearchPanel.open(mode: .copySecrets)"),
                      "An explicit search click must open secrets even if another palette is already visible")
        XCTAssertTrue(search.contains("self.copyToClipboard(snippet)"),
                      "Search results must retain the canonical authenticated copy path")
    }

    // MARK: - Source access

    /// Repo root derived from this file's location (`Tests/ExpanderEngineTests/…`).
    /// A spoken AI command's output must go back to the app the user dictated into.
    ///
    /// The transform is asynchronous — the user waits on a model — and the pipeline's legacy
    /// entry point captures whatever is frontmost when the work is *enqueued* and cannot be
    /// handed a continuation predicate. So a completion arriving after a focus change delivered
    /// the user's own selected or dictated text into whatever app had taken over, and the same
    /// route put back the rollback text when a transform failed. The guarantee lives in
    /// `SourceAppDelivery` (tested directly in `SourceAppDeliveryTests`); what this pins is that
    /// the voice path actually goes through it, which is not expressible as a runtime assertion.
    func testVoiceAIOutputIsDeliveredOnlyToTheAppItWasDictatedIn() throws {
        let controller = try source("Sources/DevTypeAppCore/VoiceDictationController.swift")

        XCTAssertTrue(
            controller.contains("SourceAppDelivery.perform(sourceApp: destination"),
            "AI output must be delivered through the source-app gate, not to whatever is frontmost"
        )
        XCTAssertTrue(
            controller.contains("shouldContinue: shouldContinue"),
            "The pipeline's later stages must stay bound to the originating process"
        )
        XCTAssertFalse(
            controller.contains("swallowedFinalKey:"),
            "The legacy inject overload takes no continuation predicate and captures a fresh "
                + "target — it must not be how voice AI output reaches a field"
        )

        // The destination has to be read before the model is asked, not after it answers.
        let capture = try XCTUnwrap(
            controller.range(of: "let destination = lock.withLock { sessionSourceApp }"),
            "the dictation's own target app must be captured for the transform"
        )
        let transform = try XCTUnwrap(controller.range(of: "AITextTransformer.shared.transform("))
        XCTAssertTrue(
            capture.upperBound <= transform.lowerBound,
            "Reading the destination after the transform completes reads a focus that may have moved"
        )

        // Failure rollback is the same private text and must take the same route.
        XCTAssertTrue(
            controller.contains("private func restore(_ text: String?, to destination: NSRunningApplication?)"),
            "Restoring text after a failed transform must be destination-bound too"
        )
    }

    private static var repoRoot: URL {
        SourceTree.root
    }

    /// `url`'s repo-relative path, attributed to its type family's primary file: a hit in
    /// `Type+Role.swift` reports as `Type.swift`, so "only in the owner" checks survive a split.
    private static func familyRelativePath(_ url: URL) -> String {
        SourceTree.familyPrimary(of: String(url.path.dropFirst(repoRoot.path.count + 1)))
    }

    /// Source with comments removed.
    ///
    /// These tests search for the same tokens the surrounding comments *explain* (the fix for
    /// the focus bug is documented right next to the call it guards), so scanning raw text
    /// matches the documentation and not the code. Stripping comments first is what makes the
    /// assertions mean what they say.
    /// A text view handed to a scroll view as its document view must be told to follow the
    /// viewport's width.
    ///
    /// A scroll view does not size its document view. `NSTextView()` starts at a zero frame,
    /// so without `autoresizingMask = [.width]` (and an unbounded `maxSize`, which otherwise
    /// captures whatever width the scroll view had when it was first tiled) the text view
    /// keeps its birth width forever. On the shipped 1.2.0 build that width was zero in the
    /// AI preview panel: its accessibility tree read `AXScrollArea [632x277]` wrapping
    /// `AXTextArea [0x277]` carrying the whole result — present in the text storage,
    /// announced to VoiceOver, inserted correctly by Replace, and drawn nowhere.
    ///
    /// Whether AppKit happens to give it a usable width depends on when the scroll view is
    /// first tiled, which differs between a test process and the shipped app — so the panel
    /// tests could not see it. This is the invariant that holds in both.
    func testEveryTextViewInAScrollViewIsToldToFollowItsViewport() throws {
        let owners = try sourceFilesContaining(".documentView = ")
        XCTAssertFalse(owners.isEmpty, "expected to find scroll views with document views")

        for path in owners.sorted() {
            let text = try source(path)
            // Only the sites that put an NSTextView in the scroll view are in scope; a table
            // or a custom document view sizes itself by other means.
            guard text.contains("NSTextView(") else { continue }
            XCTAssertTrue(
                text.contains("autoresizingMask = [.width]"),
                "\(path): a document-view text view must follow its viewport's width, "
                    + "or it keeps whatever width it was born with — zero, in the shipped preview panel"
            )
            XCTAssertTrue(
                text.contains("isVerticallyResizable = true"),
                "\(path): a document-view text view must be allowed to grow as text arrives"
            )
            XCTAssertTrue(
                text.contains("widthTracksTextView = true"),
                "\(path): the text container must follow the text view, or glyphs wrap to the old width"
            )
            XCTAssertTrue(
                text.contains("CGFloat.greatestFiniteMagnitude"),
                "\(path): maxSize must not be left to capture the viewport width at birth"
            )
        }
    }

    /// Modal form sheets (`FormKeyablePanel` and `ModalSheetWindow`) must construct editable
    /// multiline text views through `FormMultilineTextView` rather than a plain `NSTextView`,
    /// or Tab and Shift-Tab trap keyboard focus and violate Full Keyboard Access.
    ///
    /// Read-only log viewers, crash reporters, and field editors outside modal form sheets are
    /// excluded. The only permitted plain `NSTextView` instances inside modal panels are
    /// explicitly non-editable (`isEditable = false`) preview surfaces.
    static func modalFormSheetPlainEditableTextViewOffenders(in files: [String: String]) -> [String] {
        let frameworkDefinitions: Set<String> = [
            "Sources/DevTypeAppCore/FloatingPanelChrome.swift",
            "Sources/DevTypeAppCore/ModalSheetCoordinator.swift"
        ]
        let readOnlyPreviewAllowlist: [String: Int] = [
            "Sources/DevTypeAppCore/AIPreviewPanel.swift": 3,
            "Sources/DevTypeAppCore/FillInPanel.swift": 1
        ]

        var offenders: [String] = []
        for path in files.keys.sorted() {
            guard !frameworkDefinitions.contains(path), let code = files[path] else { continue }
            guard code.contains("FormKeyablePanel") || code.contains("ModalSheetWindow") else { continue }
            let plainTextViewCount = code.components(separatedBy: "NSTextView(").count - 1
            guard plainTextViewCount > 0 else { continue }

            if let allowedCount = readOnlyPreviewAllowlist[path],
               plainTextViewCount <= allowedCount,
               code.contains(".isEditable = false"),
               !code.contains(".isEditable = true") {
                continue
            }
            offenders.append(path)
        }
        return offenders
    }

    func testModalFormSheetsUseFormMultilineTextViewForEditableEditors() throws {
        let modalFamilies = try sourceFilesContaining("FormKeyablePanel")
            .union(try sourceFilesContaining("ModalSheetWindow"))
        XCTAssertFalse(modalFamilies.isEmpty, "expected to find modal form sheet families")

        var sources: [String: String] = [:]
        for path in modalFamilies.sorted() {
            sources[path] = try source(path)
        }

        let offenders = Self.modalFormSheetPlainEditableTextViewOffenders(in: sources)
        XCTAssertTrue(
            offenders.isEmpty,
            "Modal form sheets must use FormMultilineTextView (via FormMultilineTextView.makeScrollableEditor) "
                + "for editable multiline editors instead of plain NSTextView: \(offenders)"
        )

        let migratedSheets = [
            "Sources/DevTypeAppCore/AISandboxSheet.swift",
            "Sources/DevTypeAppCore/SnippetEditorSheet.swift",
            "Sources/DevTypeAppCore/FillInBuilderSheet.swift",
            "Sources/DevTypeAppCore/TestExpansionLab.swift"
        ]
        for path in migratedSheets {
            let text = try source(path)
            XCTAssertTrue(
                text.contains("FormMultilineTextView.makeScrollableEditor("),
                "\(path) must construct its multiline editor via FormMultilineTextView.makeScrollableEditor"
            )
        }

        // Verify the contract fails when a plain editable NSTextView is added to a modal form sheet,
        // while excluding non-modal read-only viewers.
        let syntheticSamples: [String: String] = [
            "Sources/DevTypeAppCore/NewModalFormSheet.swift": """
            final class NewModalFormPanel: FormKeyablePanel {}
            final class NewModalFormSheet: NSViewController {
                let editor = NSTextView()
            }
            """,
            "Sources/DevTypeAppCore/ReadOnlyLogViewer.swift": """
            final class ReadOnlyLogViewer: NSWindowController {
                let logView = NSTextView()
            }
            """
        ]
        XCTAssertEqual(
            Self.modalFormSheetPlainEditableTextViewOffenders(in: syntheticSamples),
            ["Sources/DevTypeAppCore/NewModalFormSheet.swift"],
            "Contract must flag a plain editable NSTextView in a modal form sheet and ignore non-modal viewers"
        )
    }

    /// HIToolbox's Text Input Source APIs trap off the main queue on macOS 27 (1.2.1 crash). One
    /// main-asserting owner calls them; everything else reads its snapshot.
    func testTextInputSourceAPIsLiveOnlyInTheKeyboardLayoutOwner() throws {
        let owner = "Sources/ExpanderEngine/Engine/KeyboardLayoutState.swift"
        // Any HIToolbox text-input surface, not a list of today's function names: a new TIS*/TSM*
        // call added elsewhere has the same off-main trap.
        let pattern = try NSRegularExpression(
            pattern: #"\b(TIS[A-Z]\w*|TSM[A-Z]\w*|kTIS\w*|UCKeyTranslate|LMGetKbdType|KBGetLayoutType)\b"#)
        let sourcesRoot = Self.repoRoot.appendingPathComponent("Sources", isDirectory: true)
        let files = try XCTUnwrap(FileManager.default.enumerator(
            at: sourcesRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]))
        var offenders: [String: Set<String>] = [:]
        var ownerHits = 0
        for case let url as URL in files where url.pathExtension == "swift" {
            guard let raw = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let code = Self.strippingComments(raw)
            let range = NSRange(code.startIndex..., in: code)
            let relative = Self.familyRelativePath(url)
            for match in pattern.matches(in: code, range: range) {
                if relative == owner { ownerHits += 1; continue }
                let token = String(code[Range(match.range, in: code)!])
                offenders[relative, default: []].insert(token)
            }
        }
        XCTAssertTrue(offenders.isEmpty, "Text Input Source APIs may appear only in \(owner): \(offenders)")
        XCTAssertGreaterThan(ownerHits, 0, "the owner no longer uses TIS; the scan is checking nothing")
        let text = try source(owner)
        let refresh = try XCTUnwrap(text.range(of: "func refresh() {"))
        XCTAssertTrue(String(text[refresh.upperBound...].prefix(120))
                        .contains("dispatchPrecondition(condition: .onQueue(.main))"),
                      "The refresh that calls TIS must assert the main queue first")
    }

    /// `readQueue` runs the whole selection ladder off main. `NSWorkspace` is resolved on main in
    /// `Platform.live.frontmostApp` before dispatch and nowhere else in the reader, and the reader
    /// never blocks on main. (`SelectionReaderThreadingTests` covers the behaviour; this keeps a
    /// later edit from re-adding the call in a spot the seam cannot see.)
    func testSelectionReaderTouchesNSWorkspaceOnlyInThePlatformSeamAndNeverBlocksOnMain() throws {
        let text = try source("Sources/ExpanderEngine/AI/SelectionReader.swift")
        let uses = text.components(separatedBy: "NSWorkspace").count - 1
        XCTAssertEqual(uses, 1, "NSWorkspace may appear once in SelectionReader: Platform.live.frontmostApp")
        let live = try XCTUnwrap(text.range(of: "static let live = Platform("))
        let readOffMain = try XCTUnwrap(text.range(of: "private static func readOffMain("))
        let use = try XCTUnwrap(text.range(of: "NSWorkspace"))
        XCTAssertTrue(live.lowerBound < use.lowerBound && use.lowerBound < readOffMain.lowerBound,
                      "The one NSWorkspace read must sit inside Platform.live")
        XCTAssertFalse(text.contains("DispatchQueue.main.sync"),
                       "readQueue must never wait on main: main may be waiting on readQueue")
    }

    /// The monitor's per-notification refresh must not drag a whole document over AX IPC, and its
    /// observer callback must only hop: every AX read goes through `Environment.axReads`.
    func testSelectionMonitorRefreshSkipsValueSliceAndKeepsAXOffTheCallback() throws {
        let text = try source("Sources/ExpanderEngine/AI/SelectionMonitor.swift")
        XCTAssertTrue(text.contains("allowValueSlice: false"),
                      "The monitor's live selected-text read must not use the kAXValue-slice rung")
        XCTAssertFalse(text.contains("AXContextChecker.shared.focusedElement()"),
                       "consumeSelection must not run its own focus query")
        XCTAssertFalse(text.contains("SelectionReader.copySelectedText(from: element"),
                       "Refresh reads go through environment.axReads so they stay off main")
        let callback = try XCTUnwrap(text.range(of: "private func selectionObserverCallback("))
        let body = String(text[callback.upperBound...])
        XCTAssertTrue(body.contains("monitor.handleAXNotification()"))
        XCTAssertFalse(body.contains("refreshCacheFromFocus"))
    }

    /// The snippet editor's script approval handler replaces `ScriptTrustLedger.approveWithGate` in
    /// tests. If it were mutable after construction, any module code could swap in a closure that
    /// trusts a script hash without the biometric gate, so it is a `let` set only through init.
    func testScriptApprovalHandlerIsFixedAtConstruction() throws {
        let editor = try source("Sources/DevTypeAppCore/SnippetEditorSheet.swift")
        XCTAssertTrue(
            editor.contains("let scriptApprovalHandler: ScriptApprovalHandler"),
            "scriptApprovalHandler must be an immutable stored property"
        )
        XCTAssertFalse(
            editor.contains("var scriptApprovalHandler"),
            "a mutable scriptApprovalHandler lets module code bypass the biometric gate"
        )
        XCTAssertTrue(
            editor.contains("scriptApprovalHandler: @escaping ScriptApprovalHandler = SnippetEditorController.gatedScriptApproval"),
            "production construction must default to the gated ledger approval"
        )
    }

    private func source(_ relativePath: String) throws -> String {
        guard let text = try? SourceTree.text(relativePath) else {
            XCTFail("Could not read \(relativePath) at \(SourceTree.root.appendingPathComponent(relativePath).path)")
            return ""
        }
        return Self.strippingComments(text)
    }

    private func sourceFilesContaining(_ token: String) throws -> Set<String> {
        let sourcesRoot = Self.repoRoot.appendingPathComponent("Sources", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: sourcesRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            XCTFail("Could not enumerate source files at \(sourcesRoot.path)")
            return []
        }

        var matches: Set<String> = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            guard let text = try? String(contentsOf: url, encoding: .utf8),
                  Self.strippingComments(text).contains(token) else { continue }
            matches.insert(Self.familyRelativePath(url))
        }
        return matches
    }

    /// Removes `//` line comments and `/* */` blocks. Deliberately simple: it does not parse
    /// string literals, which is safe here because every token these tests search for is code.
    static func strippingComments(_ text: String) -> String {
        var out = ""
        var inBlock = false

        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var kept = ""
            let chars = Array(line)
            var i = 0
            while i < chars.count {
                if inBlock {
                    if i + 1 < chars.count, chars[i] == "*", chars[i + 1] == "/" {
                        inBlock = false
                        i += 2
                        continue
                    }
                    i += 1
                    continue
                }
                if i + 1 < chars.count, chars[i] == "/", chars[i + 1] == "/" {
                    break   // line comment: drop the remainder
                }
                if i + 1 < chars.count, chars[i] == "/", chars[i + 1] == "*" {
                    inBlock = true
                    i += 2
                    continue
                }
                kept.append(chars[i])
                i += 1
            }
            out += kept + "\n"
        }
        return out
    }

    /// Byte offset of `needle`, or `nil`. Used for ordering assertions.
    private func offset(of needle: String, in text: String) -> Int? {
        text.range(of: needle).map { text.distance(from: text.startIndex, to: $0.lowerBound) }
    }

    // MARK: - Selection must be captured before DevType steals focus

    /// `SelectionReader` resolves the *system-wide* focused element. Once
    /// `NSApp.activate(ignoringOtherApps:)` makes DevType frontmost, that element is our own
    /// search field, so any later read returns nil and every palette AI command reports
    /// "no text selected".
    ///
    /// Regression for: ⌘/ palette AI commands always failing with "no text selected" while
    /// ⌘⌥A worked, because `runPaletteAI` read the selection after the panel was already key.
    func testInlineSearchPanelReadsSelectionBeforeActivatingDevType() throws {
        let text = try source("Sources/DevTypeAppCore/InlineSearchPanel.swift")

        guard let readOffset = offset(of: "SelectionReader.readSelection {", in: text) else {
            return XCTFail(
                "InlineSearchPanel must capture the selection at panel-open time. "
                    + "Without it, palette commands have no selection to act on."
            )
        }
        XCTAssertFalse(
            text.contains("NSApp.activate("),
            "InlineSearchPanel must present via InteractiveOverlayCoordinator without calling NSApp.activate."
        )
        guard let presentOverlayOffset = offset(of: "InteractiveOverlayCoordinator.shared.present(", in: text) else {
            return XCTFail("Expected InlineSearchPanel to present via InteractiveOverlayCoordinator.")
        }

        XCTAssertLessThan(
            readOffset,
            presentOverlayOffset,
            "InlineSearchPanel must read the selection BEFORE presenting the panel. "
                + "After the panel becomes key the system-wide focused element is DevType's own search "
                + "field, so the read returns nil and every palette AI/text command fails."
        )

        // The read completes off main, so textual order is not enough: presenting from `open`
        // before the read lands would make the panel key too early. Presentation must live in
        // `present`, which `open` reaches only from the read's completion.
        guard let openStart = offset(of: "static func open(", in: text),
              let presentStart = offset(of: "private static func present(", in: text),
              openStart < presentStart else {
            return XCTFail("Could not locate open/present in InlineSearchPanel.")
        }
        let openBody = String(
            text[text.index(text.startIndex, offsetBy: openStart)..<text.index(text.startIndex, offsetBy: presentStart)]
        )
        XCTAssertFalse(
            openBody.contains("InteractiveOverlayCoordinator.shared.present("),
            "open must not present the panel; only the read's completion may build and show it."
        )
        guard let completionOffset = offset(of: "SelectionReader.readSelection {", in: openBody),
              let presentCall = offset(of: "present(", in: openBody) else {
            return XCTFail("open must hand the read's outcome to present from the completion.")
        }
        XCTAssertLessThan(completionOffset, presentCall)
    }

    /// The initial palette dispatcher must consume the captured selection, never re-read while
    /// DevType's panel is still key. Selection-dependent AI recovery lives in `runPaletteAI`,
    /// after the panel closes and the source app has explicitly been reactivated.
    func testPaletteCommandHandlersDoNotReReadSelectionLive() throws {
        let text = try source("Sources/DevTypeAppCore/AppDelegate.swift")

        // `handlePaletteCommand` is the dispatcher's whole body; `runPaletteAI` is a separate
        // function that may live in another file of the family and is deliberately not in it.
        let region = try SourceTree.functionBody("func handlePaletteCommand(", in: text)

        // Guard against a vacuous pass: if the region extraction ever silently yields an empty
        // or wrong slice, the absence assertion below would succeed while checking nothing.
        XCTAssertGreaterThan(
            region.count, 200,
            "Extracted palette-handler region looks too small (\(region.count) chars) — "
                + "the anchors have probably moved and this test is no longer checking anything."
        )
        XCTAssertTrue(
            region.contains("runPaletteAI("),
            "Extracted region must contain the AI palette dispatch; anchors have drifted."
        )
        XCTAssertTrue(
            region.contains("case .textOp"),
            "Extracted region must contain the text-op branch, which is the case that silently "
                + "fell back to the clipboard when the live selection read returned nil."
        )

        XCTAssertFalse(
            region.contains("SelectionReader.read"),
            "The palette dispatcher must use the selection captured by InlineSearchPanel at "
                + "panel-open time. A live read while our own panel is key always resolves the "
                + "wrong app; only runPaletteAI may retry after restoring source focus."
        )
    }

    /// Codex currently exposes no focused AX candidate for its composer. The selection captured
    /// while opening the command palette therefore arrives here as `noFocusedElement`. Once the
    /// user explicitly chooses an AI action, DevType must return focus to the source app and retry
    /// through the same brokered-copy fallback used by the dedicated AI hotkey.
    func testPaletteAIRecoversNoFocusAfterReactivatingTheSourceApp() throws {
        let text = try source("Sources/DevTypeAppCore/AppDelegate.swift")

        // Spans runPaletteAI through the delivery-refusal reporters that precede injectPaletteText,
        // exactly as before the split; both anchors live in AppDelegate+Palette.swift, in that order.
        guard let start = offset(of: "func runPaletteAI", in: text),
              let end = offset(of: "func injectPaletteText", in: text),
              start < end else {
            return XCTFail("Could not locate the palette AI handling region in AppDelegate.")
        }
        let region = String(
            text[text.index(text.startIndex, offsetBy: start)..<text.index(text.startIndex, offsetBy: end)]
        )

        XCTAssertTrue(
            region.contains("case .failure(.noFocusedElement)"),
            "Palette AI must distinguish a missing AX tree from real empty selection."
        )
        guard let activateOffset = offset(of: "sourceApp.activate()", in: region),
              let fallbackOffset = offset(
                  of: "SelectionReader.readSelectionForExplicitAIAction {",
                  in: region
              ) else {
            return XCTFail(
                "Palette AI must reactivate the source app, then retry with the brokered "
                    + "clipboard fallback after a no-focus capture."
            )
        }
        XCTAssertLessThan(
            activateOffset,
            fallbackOffset,
            "The selection retry must run only after focus has returned to the source app."
        )
    }

    /// The first recovery fix checked focus in AppDelegate and then entered a selection read
    /// that can spend 1.5 seconds probing AX before it posts its fallback copy. Focus can change
    /// inside that window. The original source pid must therefore be carried through the reader
    /// and revalidated by the clipboard broker immediately before it posts ⌘C.
    func testClipboardFallbackPinsTheOriginalSourceThroughTheCopyPost() throws {
        let reader = try source("Sources/ExpanderEngine/AI/SelectionReader.swift")
        let broker = try source("Sources/ExpanderEngine/Engine/PasteboardBroker.swift")

        XCTAssertTrue(
            reader.contains("expectedFrontmostPID: frontmostPID"),
            "SelectionReader must pass the source pid captured before AX probing to the copy broker."
        )
        XCTAssertTrue(
            broker.contains("expectedFrontmostPID"),
            "PasteboardBroker must accept a pinned source pid for immediate pre-post validation."
        )
        XCTAssertTrue(
            broker.contains("sourceAppChanged"),
            "A focus change must be diagnosable, not collapsed into a generic post failure."
        )
    }

    /// Focus polling is policy, not AppDelegate UI glue. Keeping the transition table in the
    /// engine makes termination, exhausted budgets, nil frontmost state, and matching pids
    /// directly unit-testable instead of relying on source-shape assertions alone.
    func testPaletteFocusRecoveryUsesTheCanonicalSelectionPolicy() throws {
        let text = try source("Sources/DevTypeAppCore/AppDelegate.swift")
        XCTAssertTrue(
            text.contains("SelectionReader.sourceFocusRetryDecision("),
            "AppDelegate must delegate focus recovery decisions to the tested engine policy."
        )
    }

    /// Synthetic copy is not a general selection-reader option. A Boolean at the public boundary
    /// lets any future caller turn it on without naming the user gesture that authorizes it. Keep
    /// the ordinary reader AX-only and expose one deliberately named AI-only entry point.
    func testClipboardFallbackRequiresTheExplicitAIEntryPoint() throws {
        let reader = try source("Sources/ExpanderEngine/AI/SelectionReader.swift")
        XCTAssertFalse(
            reader.contains("allowClipboardFallback: Bool"),
            "A public Boolean makes synthetic copy an ambient option instead of an explicit-AI capability."
        )
        XCTAssertTrue(
            reader.contains("readSelectionForExplicitAIAction("),
            "The fallback must be reachable only through a deliberately named explicit-AI entry point."
        )

        for path in [
            "Sources/DevTypeAppCore/AITransformFlow.swift",
            "Sources/DevTypeAppCore/AppDelegate.swift",
            "Sources/DevTypeAppCore/VoiceDictationController.swift",
        ] {
            let text = try source(path)
            XCTAssertTrue(
                text.contains("SelectionReader.readSelectionForExplicitAIAction {"),
                "\(path) is an authorized explicit-AI path and must use the named entry point."
            )
            XCTAssertFalse(
                text.contains("allowClipboardFallback"),
                "\(path) must not retain the old ambient Boolean escape hatch."
            )
        }

        // The invariant is the exact *set* of authorized files; file-enumeration order
        // is incidental, so compare as sets and report the difference either way.
        let authorized: Set<String> = [
            "Sources/ExpanderEngine/AI/SelectionReader.swift",
            "Sources/DevTypeAppCore/AITransformFlow.swift",
            "Sources/DevTypeAppCore/VoiceDictationController.swift",
            "Sources/DevTypeAppCore/AppDelegate.swift",
        ]
        let actual = Set(try sourceFilesContaining("readSelectionForExplicitAIAction"))
        XCTAssertEqual(
            actual,
            authorized,
            """
            No non-AI source path may acquire the synthetic-copy capability.
            unexpected: \(actual.subtracting(authorized).sorted())
            missing:    \(authorized.subtracting(actual).sorted())
            """
        )
    }

    /// A fallback capture can be a real selection or an editor's copy-current-line behavior.
    /// The action picker must not represent that ambiguous provenance as AX-verified selection.
    func testClipboardFallbackPreviewNamesItsAmbiguousProvenance() throws {
        let flow = try source("Sources/DevTypeAppCore/AITransformFlow.swift")
        let panel = try source("Sources/DevTypeAppCore/AIActionPanel.swift")
        XCTAssertNotNil(
            flow.range(
                of: #"presentWithContext\(\s*resolved\.text,\s*resolved\.source,"#,
                options: .regularExpression
            ),
            "The hotkey flow must carry the captured selection's provenance forward."
        )
        XCTAssertNotNil(
            flow.range(
                of: #"AIActionPanel\.present\(\s*input: inputText,\s*source: source,"#,
                options: .regularExpression
            ),
            "The hotkey flow must carry selection provenance into the pre-action preview."
        )
        XCTAssertTrue(
            panel.contains("source: SelectionReader.Source"),
            "AIActionPanel must accept the provenance needed to label a copy fallback honestly."
        )
        XCTAssertTrue(
            panel.contains("ai.palette.clipboardPreview"),
            "Clipboard fallback text must be labeled as copied/ambiguous, not as verified selected text."
        )
    }

    // MARK: - A custom transform must carry the instructions the user typed

    /// The action panel ran `.custom` and left the typed instruction in its text field: the
    /// pick was a bare `AITransformKind`, and the hotkey flow hard-coded `customInstructions:
    /// nil`. `.custom`'s prompt is a wrapper that defers to those instructions, so the model
    /// got no direction at all. Both halves of the pairing are asserted here.
    func testHotkeyPathCarriesTypedCustomInstructions() throws {
        let flow = try source("Sources/DevTypeAppCore/AITransformFlow.swift")
        let panel = try source("Sources/DevTypeAppCore/AIActionPanel.swift")

        XCTAssertTrue(
            panel.contains("AIActionSelection.confirmingReturn"),
            "The panel must resolve ⏎ through AIActionSelection so kind and instructions travel together."
        )
        XCTAssertTrue(
            flow.contains("customInstructions: picked.customInstructions"),
            "The hotkey flow must forward the picked instructions into the transform."
        )
        XCTAssertFalse(
            flow.contains("customInstructions: nil"),
            "No path may hard-code away the instructions a `.custom` transform is made of."
        )
    }

    /// A focused `NSTextField` is not the window's first responder — its field editor is —
    /// so identity comparisons against the control silently never match. That is how ⏎ in
    /// the instruction field ran the highlighted row, and how digits typed into either field
    /// fired the 1–9 quick picks instead of being typed.
    func testActionPanelAsksTheFieldEditorWhoIsBeingEdited() throws {
        let panel = try source("Sources/DevTypeAppCore/AIActionPanel.swift")
        XCTAssertTrue(
            panel.contains("currentEditor() != nil"),
            "Editing state must come from the field editor, not from a first-responder comparison."
        )
        XCTAssertFalse(
            panel.contains("firstResponder ===") || panel.contains("firstResponder !=="),
            "Comparing the window's first responder against an NSTextField never matches."
        )
    }

    /// A snippet whose AI action is Custom keeps its instructions in its body. When that body
    /// is blank the expansion must be refused *before* `performGuardedErase` — refusing after
    /// it would take the user's trigger away and give nothing back.
    func testBlankCustomSnippetIsRefusedBeforeTheTriggerIsErased() throws {
        let engine = try source("Sources/ExpanderEngine/Engine/EventTapEngine.swift")
        guard let refusal = engine.range(of: "Custom AI transform has no instructions") else {
            return XCTFail("The typed AI path must refuse a Custom snippet with no instructions.")
        }
        guard let erase = engine.range(of: "performGuardedErase") else {
            return XCTFail("Expected the typed AI path to erase the trigger via performGuardedErase.")
        }
        XCTAssertTrue(
            refusal.lowerBound < erase.lowerBound,
            "The refusal must come before the erase, or the trigger is destroyed for nothing."
        )
    }

    /// The authoring boundary: the snippet editor refuses to save a Custom snippet with no
    /// instructions, so the failure surfaces while the user is writing it rather than at the
    /// moment they type the trigger.
    ///
    /// The save-time validation lives in the editor's form state (`SnippetEditorSheet+FormState`)
    /// since the editor's AI mode was unified; `SnippetEditorFormStateTests` drives it.
    func testSnippetEditorRefusesACustomSnippetWithNoInstructions() throws {
        let formState = try source("Sources/DevTypeAppCore/SnippetEditorSheet+FormState.swift")
        guard let customCase = formState.range(of: "case .some(.custom):") else {
            return XCTFail("The editor must recognise a Custom AI snippet when validating the body.")
        }
        let afterCustomCase = formState[customCase.upperBound...].prefix(400)
        XCTAssertTrue(
            afterCustomCase.contains("AIActionSelection.normalized(replacement) == nil")
                && afterCustomCase.contains("bodyValidation = .missingCustomInstructions"),
            "A Custom AI snippet with a blank body must be refused at save time."
        )
        XCTAssertTrue(
            formState.contains("editor.error.customInstructions"),
            "A refused save must say why, in the user's language."
        )
    }

    /// The preview panel's tone menu is a refinement of the request, not a replacement for
    /// it — it once assigned over the instruction the user had typed.
    func testPreviewPanelToneDoesNotReplaceAuthoredInstructions() throws {
        let preview = try source("Sources/DevTypeAppCore/AIPreviewPanel.swift")
        XCTAssertTrue(
            preview.contains("AIActionSelection.merged([authoredInstructions, toneInstruction])"),
            "Tone must be merged with the user's own instructions, never assigned over them."
        )
        XCTAssertFalse(
            preview.contains("customInstructions ="),
            "`customInstructions` is derived; assigning to it is what discarded authored text."
        )
    }

    // MARK: - Failed selection reads must explain themselves

    /// Every path that tells the user there is no selection must render the *typed* failure.
    /// Hard-coding `ai.alert.noSelection.message` there is how a revoked Accessibility grant,
    /// an active Secure Input session, and a muted app all came to say "Select text first" —
    /// advice the user has already followed, pointing at none of the three real causes.
    func testSelectionFailuresAreReportedWithTheirOwnReason() throws {
        for path in ["Sources/DevTypeAppCore/AITransformFlow.swift", "Sources/DevTypeAppCore/AppDelegate.swift"] {
            let text = try source(path)
            guard text.contains("SelectionReader.read") || text.contains("selection.failure")
                    || text.contains("case .selection(") else {
                continue
            }
            XCTAssertTrue(
                text.contains("failure.message(loc:") || text.contains("failure?.message(loc:"),
                "\(path) resolves a selection but never renders the typed failure message."
            )
        }
    }

    /// The AI hotkey path must ask for the reason, not just the text. `readSelectedText()`
    /// discards it, and this entry point is the one that pops the alert.
    func testAIHotkeyPathUsesTheTypedOutcome() throws {
        let text = try source("Sources/DevTypeAppCore/AITransformFlow.swift")
        guard let start = offset(of: "static func presentFromHotkey", in: text),
              let end = offset(of: "static func presentFromEngine", in: text),
              start < end else {
            return XCTFail("Could not locate presentFromHotkey in AITransformFlow.")
        }
        let region = String(
            text[text.index(text.startIndex, offsetBy: start)..<text.index(text.startIndex, offsetBy: end)]
        )
        XCTAssertTrue(
            region.contains("SelectionReader.readSelectionForExplicitAIAction {"),
            "presentFromHotkey must use the explicit-AI reader so the alert can name the real cause, "
                + "and it is the one path that opts into the brokered ⌘C fallback — the captured "
                + "text is shown in the action panel before anything is written back."
        )
        XCTAssertFalse(
            region.contains("readSelectedText()"),
            "readSelectedText() throws the failure reason away."
        )
    }

    // MARK: - AppKit helpers must not run on the inject queue

    /// `TextInjectionPipeline` fires its completion on `com.devtype.inject`, and three inject
    /// completions call `refreshStatusItemUI()`. Updating the status badge runs AutoLayout,
    /// and AutoLayout off-main aborts the process rather than degrading.
    ///
    /// Regression for: SIGABRT in `_AssertAutoLayoutOnAllowedThreadsOnly` via
    /// `PillBadgeView.updateCornerRadius()` ← `refreshStatusItemUI()` ←
    /// `injectAIReplacement`'s completion, on queue `com.devtype.inject`.
    func testRefreshStatusItemUIHopsToMainThread() throws {
        let text = try source("Sources/DevTypeAppCore/AppDelegate.swift")

        guard let start = offset(of: "func refreshStatusItemUI()", in: text) else {
            return XCTFail("Could not locate refreshStatusItemUI() in AppDelegate.")
        }
        let startIndex = text.index(text.startIndex, offsetBy: start)
        // The guard must be the first thing in the body — inspect a small prefix only.
        let prefix = String(text[startIndex...].prefix(400))

        XCTAssertTrue(
            prefix.contains("Thread.isMainThread"),
            "refreshStatusItemUI() must funnel to the main thread before touching AppKit. "
                + "It is called from TextInjectionPipeline completions, which run on the serial "
                + "com.devtype.inject queue; AutoLayout off-main aborts the process."
        )
        XCTAssertTrue(
            prefix.contains("DispatchQueue.main.async"),
            "refreshStatusItemUI() must re-dispatch to main when called off-main, not return early."
        )
    }

    /// The debug-only contract helper must stay debug-only. Making it unconditional would
    /// convert latent off-main calls into new production crashes.
    func testMainThreadContractHelperIsDebugOnly() throws {
        let text = try source("Sources/DevTypeAppCore/MainThreadContract.swift")

        XCTAssertTrue(
            text.contains("dispatchPrecondition(condition: .onQueue(.main))"),
            "assertMainThread() must assert main-queue execution."
        )
        XCTAssertTrue(
            text.contains("#if DEBUG"),
            "assertMainThread() must be debug-only so release behaviour is unchanged."
        )
    }

    /// AppKit helpers that mutate the status item / menus carry the contract, so a future
    /// off-main caller fails at the real call site instead of deep inside CoreAutoLayout.
    func testAppKitHelpersDeclareMainThreadContract() throws {
        let appDelegate = try source("Sources/DevTypeAppCore/AppDelegate.swift")
        let theme = try source("Sources/DevTypeAppCore/DevTypeTheme.swift")

        for (name, marker, text) in [
            ("rebuildRecentMenu()", "func rebuildRecentMenu()", appDelegate),
            ("PillBadgeView.update(text:tint:)", "func update(text: String, tint newTint: NSColor)", theme)
        ] {
            guard let start = offset(of: marker, in: text) else {
                XCTFail("Could not locate \(name).")
                continue
            }
            let startIndex = text.index(text.startIndex, offsetBy: start)
            let prefix = String(text[startIndex...].prefix(400))
            XCTAssertTrue(
                prefix.contains("assertMainThread()"),
                "\(name) mutates AppKit state and must call assertMainThread() so an off-main "
                    + "caller fails at this call site in debug rather than aborting inside AppKit."
            )
        }
    }
    // MARK: - Secrets

    /// A password is not a template. Every route that resolves a secret must use the stored value
    /// verbatim — running one through `MacroRenderer` would corrupt any value containing `{{`, and
    /// could resolve a nested `{{snippet:…}}` inside it.
    func testSecretResolutionNeverGoesThroughTheMacroRenderer() throws {
        let flow = try source("Sources/DevTypeAppCore/SecretMenuFlow.swift")
        guard let secretBranch = flow.range(of: "if snippet.isSecret {"),
              let renderCall = flow.range(of: "MacroRenderer.expand") else {
            return XCTFail("SecretMenuFlow no longer has the shape this contract describes.")
        }
        XCTAssertTrue(
            secretBranch.upperBound < renderCall.lowerBound,
            "The secret branch must return before the renderer is reached."
        )

        // Every secret read funnels through `SecretMenuFlow.resolve`, which is where the
        // Touch ID gate lives. A surface that reached into `SecretStore` directly would be a
        // path around the gate — and the next one to be added would copy whichever example it
        // found first.
        let appDelegate = try source("Sources/DevTypeAppCore/AppDelegate.swift")
        XCTAssertFalse(
            appDelegate.contains("SecretStore.shared.secret("),
            "Read secrets through `SecretMenuFlow.resolve`, never straight from the store."
        )
        XCTAssertTrue(appDelegate.contains("SecretMenuFlow.resolve("))
    }

    /// The same contract, stated over the whole tree rather than over the one file that happened
    /// to break it first. Naming only `AppDelegate` meant a surface added anywhere else — the
    /// secret editor's Show button was one — could read the keychain directly and still pass.
    ///
    /// Two files are allowed to touch the store: the resolver, which owns the gate and reads only
    /// after it, and the edit transaction, whose read is the rollback snapshot of a value the user
    /// is replacing. Anywhere else is a path around Touch ID.
    func testNoSurfaceOutsideTheResolverAndTransactionReadsTheStoreDirectly() throws {
        let permitted: Set<String> = [
            "Sources/DevTypeAppCore/SecretMenuFlow.swift",
            "Sources/DevTypeAppCore/SnippetEditTransaction.swift"
        ]
        let readers = try sourceFilesContaining(".secret(for:")
        XCTAssertFalse(readers.isEmpty, "The contract must still be checking a token that exists.")
        XCTAssertEqual(
            readers.subtracting(permitted), [],
            "Read secrets through `SecretMenuFlow.resolve`, never straight from the store."
        )

        // Revealing a stored secret in the editor is a read of secret material like any other.
        let editor = try source("Sources/DevTypeAppCore/SecretEditorSheet.swift")
        XCTAssertTrue(
            editor.contains("SecretMenuFlow.resolve("),
            "Showing a stored secret must go through the gated resolver."
        )
    }

    /// The library file is the thing this feature exists to keep a password out of. The redaction
    /// lives in `encode(to:)` precisely so no writer has to remember it — assert it is still there
    /// rather than trusting that every future exporter looks it up.
    func testSecretRedactionStaysInTheEncoder() throws {
        let model = try source("Sources/ExpanderEngine/Models/SnippetModel.swift")
        XCTAssertTrue(
            model.contains("try c.encode(isSecret ? \"\" : replacementText, forKey: .replacementText)"),
            "Move this out of `encode(to:)` and every exporter becomes a place a password can leak."
        )
        // The decoder's half is asserted by behaviour rather than by shape: it has already grown
        // a second field (`imagePath`, once secret-and-image became unrepresentable), and a
        // contract that pins formatting breaks on every such extension while proving less.
        let smuggled = """
        {"id":"6C4A2B1E-0000-4000-8000-000000000001","title":"t","triggerKeyword":";t",
         "replacementText":"leaked","imagePath":"leaked.png","isSecret":true}
        """
        let decoded = try JSONDecoder().decode(SnippetModel.self, from: Data(smuggled.utf8))
        XCTAssertEqual(decoded.replacementText, "", "A hand-edited library must not reintroduce it.")
        XCTAssertEqual(decoded.imagePath, "", "Secret and image is an ambiguous state on purpose.")
        XCTAssertFalse(decoded.isImageSnippet)
    }

    /// §8.10: an ordinary secret read must be structurally incapable of showing the login
    /// keychain dialog. Every `SecItemCopyMatching` in the store runs inside the UI-suppressed
    /// wrapper except exactly one — the interactive fetch inside `migrateLegacy`, which the UI
    /// reaches only through an alert that announces the dialogs first.
    /// The one line a bug report shows for secrets is "Keychain last read". Synthesizing
    /// `errSecInteractionNotAllowed` there reported the policy ("we refuse to prompt") instead
    /// of the cause, making a re-partitioned ACL (`errSecAuthFailed` — repaired by the
    /// authorization pass) indistinguishable from a locked keychain.
    func testTheKeychainReadReportsItsCauseNotOurPolicy() throws {
        let store = try source("Sources/ExpanderEngine/Models/SecretStore.swift")
        guard let readResult = store.range(of: "private enum ReadResult"),
              let silently = store.range(of: "private func readSilently(") else {
            return XCTFail("SecretStore no longer has the shape this contract describes.")
        }
        XCTAssertTrue(
            String(store[readResult.lowerBound..<silently.lowerBound]).contains("case needsUser(OSStatus)"),
            "A read that needs the dialog must carry the status the keychain returned."
        )
        XCTAssertTrue(
            store.contains("case .needsUser(let status):") && store.contains("diagnostics.record(.failed(status))"),
            "The recorded outcome must be the keychain's own status, not a synthesized one."
        )
        // Exactly one synthesized status survives, and it is not a keychain refusal: the
        // archive path reporting "sealed value, no master key to open it".
        XCTAssertEqual(
            store.components(separatedBy: "record(.failed(errSecInteractionNotAllowed))").count - 1, 1,
            "A synthesized status on the keychain read hides the cause the report exists to surface."
        )
    }

    func testKeychainDialogIsReachableOnlyThroughMigration() throws {
        let store = try source("Sources/ExpanderEngine/Models/SecretStore.swift")

        // The one interactive fetch lives in migrateLegacy, after the allowInteraction guard.
        // It is epoch-neutral now — a v2 item with a re-partitioned ACL needs the same dialog —
        // but there must still be exactly one of it.
        guard let migrate = store.range(of: "public func migrateLegacy(allowInteraction:"),
              let interactive = store.range(of: "fetch with dialog") else {
            return XCTFail("SecretStore no longer has the shape this contract describes.")
        }
        XCTAssertTrue(
            migrate.upperBound < interactive.lowerBound,
            "The dialog-capable fetch must live inside migrateLegacy."
        )
        XCTAssertEqual(
            store.components(separatedBy: "fetch with dialog").count - 1, 1,
            "Exactly one dialog-capable fetch, so 'never surprise-prompts' stays checkable."
        )
        // And it must cover both epochs, or a current-epoch item stays a dead end.
        let pass = String(store[migrate.lowerBound...])
        XCTAssertTrue(
            pass.contains("legacyAccounts.union(authorizationNeeded)"),
            "The repair pass must consider current-epoch items that asked for a dialog"
        )

        // value() reports needsUser instead of ever falling through to a prompt.
        guard let valueFn = store.range(of: "public func value(account:"),
              let needsUser = store.range(of: "case .needsUser:") else {
            return XCTFail("value() no longer has the shape this contract describes.")
        }
        XCTAssertTrue(valueFn.upperBound < needsUser.lowerBound)

        // And the UI reaches migrateLegacy(allowInteraction: true) only inside the flow that
        // has just told the user how many dialogs to expect.
        let appDelegate = try source("Sources/DevTypeAppCore/AppDelegate.swift")
        XCTAssertEqual(
            appDelegate.components(separatedBy: "migrateLegacy(allowInteraction: true)").count - 1, 1,
            "One doorway: offerSecretMigration. A second caller is a second surprise prompt."
        )
        // The single call sits inside the offer's own body, not merely after it in some file.
        let offer: String
        do {
            offer = try SourceTree.functionBody("func offerSecretMigration(", in: appDelegate)
        } catch {
            return XCTFail("AppDelegate no longer has the shape this contract describes: \(error)")
        }
        XCTAssertTrue(offer.contains("migrateLegacy(allowInteraction: true)"))
    }

    /// §8.10: a locked login keychain must be diagnosed as locked, never reported as "no secret
    /// stored" — and the unlock dialog has exactly one explained doorway, like migration.
    func testLockedKeychainIsDiagnosedNotDeniedAndUnlockHasOneDoorway() throws {
        let flow = try source("Sources/DevTypeAppCore/SecretMenuFlow.swift")
        guard let lockCheck = flow.range(of: "isKeychainLocked()"),
              let missing = flow.range(of: ".failure(.secretUnavailable)") else {
            return XCTFail("SecretMenuFlow no longer has the shape this contract describes.")
        }
        XCTAssertTrue(
            lockCheck.lowerBound < missing.lowerBound,
            "Check the lock before declaring the secret missing — the fix is 'unlock', not 're-enter'."
        )

        let appDelegate = try source("Sources/DevTypeAppCore/AppDelegate.swift")
        XCTAssertEqual(
            appDelegate.components(separatedBy: "requestKeychainUnlock()").count - 1, 1,
            "One doorway: offerKeychainUnlock. A second caller is a second surprise dialog."
        )
        let offer: String
        do {
            offer = try SourceTree.functionBody("func offerKeychainUnlock(", in: appDelegate)
        } catch {
            return XCTFail("AppDelegate no longer has the shape this contract describes: \(error)")
        }
        XCTAssertTrue(offer.contains("requestKeychainUnlock()"))
    }

    /// §8.11: a keychain copy may be dropped only after the sealed copy is saved and verified —
    /// in both consolidation and the ordinary save. Reordering either is how secrets get lost.
    func testTierCopyIsDroppedOnlyAfterTheArchiveIsVerified() throws {
        let store = try source("Sources/ExpanderEngine/Models/SecretStore.swift")
        // Anchor inside ConsolidatedSecretBackingStore: the keychain tier has a `set` of its
        // own, earlier in the file, with none of this machinery.
        guard let classStart = store.range(of: "final class ConsolidatedSecretBackingStore") else {
            return XCTFail("ConsolidatedSecretBackingStore is gone; rewrite this contract.")
        }
        let consolidated = store[classStart.upperBound...]
        for function in ["public func set(_ value: String, account:", "private func consolidateLocked("] {
            guard let start = consolidated.range(of: function) else {
                return XCTFail("SecretStore no longer has the shape this contract describes.")
            }
            let body = consolidated[start.upperBound...]
            // `saveArchive(entries` also matches `saveArchive(entries, syncTombstones:)`, the
            // form that carries the sealed sync-deletion tombstones through the save (PR #394).
            guard let save = body.range(of: "saveArchive(entries"),
                  let verify = body.range(of: "verifiedOnDisk(account:"),
                  let drop = body.range(of: "tier.delete(account:") else {
                return XCTFail("\(function) no longer has the shape this contract describes.")
            }
            XCTAssertTrue(
                save.lowerBound < verify.lowerBound && verify.lowerBound < drop.lowerBound,
                "\(function): save, then prove the entry decrypts from the bytes on disk, and "
                + "only then drop the keychain copy. Reordering this is how §8.11 lost a secret."
            )
        }

        // And the master key is never trusted without the read-back that proves this identity
        // can decrypt with it tomorrow.
        // Both tiers (#249 added the iCloud one): each creation is followed by its own read-back.
        for (created, readBackFailure) in [
            ("diagnostics.note(\"master key created\"", "master key read-back failed"),
            ("diagnostics.note(\"master key created (iCloud Keychain)\"", "iCloud master key read-back failed")
        ] {
            guard let create = store.range(of: created),
                  store.range(of: readBackFailure, range: create.upperBound..<store.endIndex) != nil else {
                return XCTFail("vaultKey(createIfNeeded:) no longer reads back after: \(created)")
            }
        }
    }

    /// Secrets are filtered at the engine's own setter, not at its callers, so no future caller
    /// can put one back on the typed path.
    func testTypedPathFilterLivesInTheEngineSetter() throws {
        let engine = try source("Sources/ExpanderEngine/Engine/EventTapEngine.swift")
        XCTAssertTrue(engine.contains("newValue.filter(\\.isTypedTriggerExpandable)"))
    }

    // MARK: - Editor panel must not resize itself

    /// The editor is a fixed-size borderless panel. A window under Auto Layout holds its size only
    /// at priority 500, below every label's default compression resistance, so any label fed by
    /// typed text widened the panel with each keystroke. `contentMaxSize` never took part in the
    /// constraint solve — the v0.1.7 editor had it set and still grew — so the backstop is a
    /// required content-view size (`dtLockContentSize`), and each user-fed label is bounded at the
    /// source so it truncates legibly. `SnippetEditorPanelSizingTests` drives the live panel.
    func testEditorCannotBeGrownByItsOwnContent() throws {
        let editor = try source("Sources/DevTypeAppCore/SnippetEditorSheet.swift")

        XCTAssertTrue(
            editor.contains("previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)"),
            "Restore this and the preview label's intrinsic width widens the window again."
        )
        XCTAssertTrue(
            editor.contains("MacroPreview.clampedForStage(rendered)"),
            "The stage must be handed a bounded string, not the whole replacement."
        )
        XCTAssertTrue(
            editor.contains("panel.dtLockContentSize(NSSize(width: panelWidth, height: panelHeight))"),
            "The backstop that makes the next such bug impossible rather than merely fixed."
        )
        XCTAssertFalse(
            editor.contains("panel.contentMaxSize = fixedSize"),
            "The min/max clamp is not a layout constraint; it is what let the panel keep growing."
        )
        for label in ["triggerRuleLabel", "triggerStatusLabel", "imageNameLabel", "charCountLabel", "groupPopup"] {
            XCTAssertTrue(
                editor.contains("\(label).setContentCompressionResistancePriority(.defaultLow, for: .horizontal)"),
                "\(label) carries user text; at default resistance its width beats the window's."
            )
        }

        let chrome = try source("Sources/DevTypeAppCore/FloatingPanelChrome.swift")
        XCTAssertTrue(chrome.contains("contentView.widthAnchor.constraint(equalToConstant: size.width)"))
        XCTAssertTrue(chrome.contains("contentView.heightAnchor.constraint(equalToConstant: size.height)"))
    }

    /// The only reachable doorway to the interactive keychain pass. `migrateLegacy` repairs every
    /// account needing authorization, but `SecretMenuFlow` gates on snippet UUIDs, so without this
    /// control an unreadable master key has a repair nothing can invoke.
    func testPreferencesOffersTheSecretStorageRepair() throws {
        let prefs = try PreferencesSource.read()
        XCTAssertTrue(
            prefs.contains("#selector(repairSecretStorage)"),
            "The maintenance card must wire the repair action."
        )
        XCTAssertTrue(
            prefs.contains("secretStore: SecretStore = .shared")
                && prefs.contains("secretStore.accountsNeedingAuthorizationCount()"),
            "Gate on the unfiltered count; the snippet-filtered set is what hid the master key."
        )
        XCTAssertTrue(
            prefs.contains("store.migrateLegacy(allowInteraction: true)"),
            "The repair has to run the interactive pass; a silent one cannot fix a re-partitioned ACL."
        )
        XCTAssertTrue(
            prefs.contains("prefs.advanced.secretRepair.message"),
            "The dialog count must be explained before any system prompt appears."
        )
    }

    /// The AI preview panel holds its content at the declared size through
    /// `WindowContentSizeLock` (scaled with text size), and `animateIn` moves only the origin
    /// and opacity, so the animation never fights the required size. The free-form labels
    /// still yield to it: the header once pushed the panel to 652pt against a declared 560,
    /// which left `positionNearTop` centring a width the panel never had.
    func testAnimatedPreviewPanelBoundsItsOwnContentSize() throws {
        let preview = try source("Sources/DevTypeAppCore/AIPreviewPanel.swift")
        XCTAssertTrue(preview.contains("panel.dtLockContentSize("), "the preview must lock its content size")
        XCTAssertTrue(preview.contains("fitting: initialPolicy"), "the preview must use two-state FittingPolicy")
        XCTAssertTrue(preview.contains("errorLabel.preferredMaxLayoutWidth = max(200, targetWidth - 36)"))
        XCTAssertTrue(preview.contains("errorLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)"))
        for yielding in [
            "titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)",
            "subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)"
        ] {
            XCTAssertTrue(preview.contains(yielding), "Missing compression yield: \(yielding)")
        }

        let chrome = try source("Sources/DevTypeAppCore/FloatingPanelChrome.swift")
        let start = try XCTUnwrap(chrome.range(of: "static func animateIn(_ panel: NSPanel) {"))
        let end = try XCTUnwrap(chrome.range(of: "\n    }\n", range: start.upperBound..<chrome.endIndex))
        let animateIn = String(chrome[start.lowerBound..<end.upperBound])
        XCTAssertTrue(animateIn.contains("let finalFrame = panel.frame"))
        XCTAssertTrue(animateIn.contains("panel.setFrameOrigin(startOrigin)"))
        XCTAssertTrue(animateIn.contains("panel.animator().setFrame(finalFrame, display: true)"))
        for resizing in ["setContentSize", "finalFrame.insetBy", "size: NSSize", "width:"] {
            XCTAssertFalse(animateIn.contains(resizing), "animateIn must not change the locked size (\(resizing))")
        }
    }

    /// Abandoning a transform has to stop it, not merely ignore its answer.
    ///
    /// `discard()` used to drop the result and leave the generation running, holding
    /// `AITextTransformer`'s single-flight latch — so Retry, the tone menu and the kind menu
    /// were each refused `.busy` by the request they had just replaced, and the preview went
    /// blank. The three halves of the fix are recorded here because the machine that would
    /// otherwise catch a regression needs an on-device model, and CI has none.
    func testDiscardingATransformCancelsItAndFreesTheLatch() throws {
        let transformer = try source("Sources/ExpanderEngine/AI/AITextTransformer.swift")
        for contract in [
            "public func settled() async",
            "running?.cancel()",
            "handle.attach(task)",
            "await previous?.settled()",
            "try Task.checkCancellation()",
            "if error is CancellationError {"
        ] {
            XCTAssertTrue(transformer.contains(contract), "Missing cancellation contract: \(contract)")
        }
    }

    /// A callback from a superseded request must be refused *before* it can touch the
    /// presentation. The guards used to sit below `discardHandle = nil` and the spinner
    /// teardown, so a discarded request silenced the spinner of the request that replaced it.
    func testPreviewRefusesStaleCallbacksBeforeChangingAnything() throws {
        let preview = try source("Sources/DevTypeAppCore/AIPreviewPanel.swift")
        XCTAssertTrue(preview.contains("generation == self.generation && isCurrent()"))
        XCTAssertTrue(preview.contains("after: superseded"))

        let body = try XCTUnwrap(
            preview.range(of: "private func applyCompletion(").map { String(preview[$0.lowerBound...]) }
        )
        let guardIndex = try XCTUnwrap(body.range(of: "guard isLive(generation) else { return }")?.lowerBound)
        let mutationIndex = try XCTUnwrap(body.range(of: "stopPresentingWork()")?.lowerBound)
        let resultIndex = try XCTUnwrap(body.range(of: "switch Self.normalized(result)")?.lowerBound)
        XCTAssertLessThan(guardIndex, mutationIndex, "The liveness guard must precede any UI change")
        XCTAssertLessThan(guardIndex, resultIndex, "The liveness guard must precede the result")
        XCTAssertTrue(
            preview.contains("guard isLive(generation), let partial else { return }"),
            "A partial from a superseded request must be refused before it is rendered"
        )
    }

    /// Every fixed-size panel built the same way shares the same failure, so every one of them
    /// takes the same lock. Listing them here is what stops the next sheet from being added
    /// without it.
    func testEveryFixedSizePanelLocksItsContentSize() throws {
        for path in [
            "Sources/DevTypeAppCore/SnippetEditorSheet.swift",
            "Sources/DevTypeAppCore/GroupEditorSheet.swift",
            "Sources/DevTypeAppCore/SnippetAppScopeSheet.swift",
            "Sources/DevTypeAppCore/MacroPalettePanel.swift",
            "Sources/DevTypeAppCore/SnippetTemplatePanel.swift",
            "Sources/DevTypeAppCore/FillInPanel.swift",
            "Sources/DevTypeAppCore/FillInBuilderSheet.swift",
            "Sources/DevTypeAppCore/TestExpansionLab.swift",
        ] {
            let text = try source(path)
            XCTAssertTrue(text.contains("dtLockContentSize("), "\(path) is a fixed-size panel without the size lock.")
            // The lock reads `contentView`, so it has to follow the assignment on the same window
            // (whatever the local is called: #287 moved TestExpansionLab to `window`).
            let lock = text.range(of: #"\b\w+\.dtLockContentSize\("#, options: .regularExpression)
            let receiver = lock.map { String(text[$0].prefix { $0 != "." }) }
            let assignment = receiver.flatMap { text.range(of: "\($0).contentView = ") }
            if let assignment, let lock {
                XCTAssertLessThan(assignment.lowerBound, lock.lowerBound, "\(path): lock before the content view is installed")
            } else {
                XCTFail("\(path): expected both a content view assignment and a lock")
            }
        }
    }

    /// The behaviour chips outgrew the panel the moment a fifth was added, and the row had no
    /// trailing constraint, so the overflow ran off the edge unreachable. It scrolls now — the
    /// trailing edge is the part that makes that true.
    func testBehaviourChipsAreBoundedByThePanelWidth() throws {
        let editor = try source("Sources/DevTypeAppCore/SnippetEditorSheet.swift")
        XCTAssertTrue(editor.contains("chipsScroll.documentView = chipsRow"))
        XCTAssertTrue(
            editor.contains("chipsScroll.trailingAnchor.constraint(equalTo: titleField.trailingAnchor)"),
            "Without a trailing edge the row overflows instead of scrolling."
        )
        XCTAssertFalse(
            editor.contains("root.addSubview(chipsRow)"),
            "The row belongs to the scroller now; adding it to the root again reintroduces the "
                + "unbounded version."
        )

        // An overlay scroller floats over its content, so without a reserved band it is drawn
        // across the bottom of the pills for as long as the user is scrolling them.
        XCTAssertTrue(editor.contains("chipsScroll.automaticallyAdjustsContentInsets = false"))
        XCTAssertTrue(editor.contains("bottom: SnippetEditorSheet.chipScrollerBand"))
        XCTAssertFalse(
            editor.contains("chipsRow.bottomAnchor.constraint(equalTo: chipsScroll.contentView.bottomAnchor)"),
            "Pinned to the bottom the stack stretches across the band and the pills end up under "
                + "the scroller again."
        )
    }

    /// Copying must never put a modal in the way.
    ///
    /// The first version showed `DevTypeAlert.info` after every copy. Two problems, and the
    /// second is the serious one: the user had to dismiss a dialog to get on with a two-second
    /// task, and an alert *activates DevType*, taking focus off the password field they were
    /// about to paste into. The confirmation is a non-activating toast that any next action
    /// dismisses.
    func testCopyConfirmationIsNeverAModal() throws {
        let appDelegate = try source("Sources/DevTypeAppCore/AppDelegate.swift")
        // The switch moved out of `copyToClipboard` when the resolve step became asynchronous
        // for the Touch ID gate; the contract is about wherever the *result* is applied.
        let body: String
        do {
            body = try SourceTree.functionBody("func applyCopyResult(", in: appDelegate)
        } catch {
            return XCTFail("applyCopyResult no longer has the shape this contract describes: \(error)")
        }

        XCTAssertTrue(body.contains("ToastPanel.show"), "The success path must use the toast.")
        // `DevTypeAlert.present` survives for the *failure* path, where the user has to go and fix
        // something and a dismissible banner would be the wrong shape. Only the modal that blocks
        // a successful copy is forbidden.
        XCTAssertFalse(
            body.contains("DevTypeAlert.info"),
            "A modal on the success path both interrupts the task and steals focus from the "
                + "field the user is about to paste into."
        )
    }

    /// Every deliberate copy from the app layer must route through `ClipboardCopyRouter` so
    /// plain text snippets and palette commands are never concealed or auto-cleared as secrets,
    /// and every user copy reconciles superseded secret ownership in one step.
    func testDevTypeAppCoreRoutesCopiesThroughClipboardCopyRouter() throws {
        let appDelegate = try source("Sources/DevTypeAppCore/AppDelegate.swift")
        let applyBody = try SourceTree.functionBody("func applyCopyResult(", in: appDelegate)
        let paletteBody = try SourceTree.functionBody("func openCopyPalette(", in: appDelegate)
        let copyCommandBody = try SourceTree.functionBody("func handleCopyPaletteCommand(", in: appDelegate)

        XCTAssertTrue(
            applyBody.contains("clipboardCopyRouter.copy(.secret("),
            "Secret snippet copies must route through ClipboardCopyRouter as .secret."
        )
        XCTAssertTrue(
            applyBody.contains("clipboardCopyRouter.copy(.userText("),
            "Plain text snippet copies must route through ClipboardCopyRouter as .userText."
        )
        XCTAssertTrue(
            applyBody.contains("clipboardCopyRouter.copy(.userImage("),
            "Image snippet copies must route through ClipboardCopyRouter as .userImage."
        )
        XCTAssertTrue(
            paletteBody.contains("handleCopyPaletteCommand("),
            "Copy palette command picks must delegate to handleCopyPaletteCommand."
        )
        XCTAssertTrue(
            copyCommandBody.contains("clipboardCopyRouter.copy(.userText("),
            "Copy palette command text must route through ClipboardCopyRouter as .userText."
        )
        let searchExpansion = try SourceTree.functionBody("func expandFromSearch(", in: appDelegate)
        let plainTextArm = try XCTUnwrap(
            searchExpansion.components(separatedBy: "case .success(.plainText):").dropFirst().first,
            "expandFromSearch must handle a .plainText payload from the secret resolver explicitly."
        )
        let plainTextBody = plainTextArm.components(separatedBy: "case .").first ?? ""
        XCTAssertFalse(
            plainTextBody.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("break"),
            "A .plainText payload for a secret is a contract violation; it must fail closed, not be dropped."
        )
        XCTAssertTrue(
            plainTextBody.contains("applyCopyResult(.failure(.secretUnavailable)"),
            "A .plainText payload for a secret must surface the secret-unavailable failure."
        )
        // A keychain-locked or migration-required failure reaching the result handlers has
        // already had its one coordinator recovery attempt; dropping it with `break` leaves the
        // user with no feedback at all.
        let residualArm = try XCTUnwrap(
            applyBody.components(separatedBy: "case .failure(.migrationRequired), .failure(.keychainLocked):").dropFirst().first,
            "applyCopyResult must handle unrecovered keychain-locked / migration failures explicitly."
        )
        let residualBody = residualArm.components(separatedBy: "case .").first ?? ""
        XCTAssertTrue(
            residualBody.contains("showUnrecoveredSecretAccessNotice("),
            "An unrecovered keychain-locked / migration failure must show the existing locked/migration toast."
        )
        let noticeBody = try SourceTree.functionBody("func showUnrecoveredSecretAccessNotice(", in: appDelegate)
        XCTAssertTrue(
            noticeBody.contains("unrecoveredSecretAccessNotice(for:") && noticeBody.contains("ToastPanel.show("),
            "The unrecovered-access notice must be shown as the non-activating toast."
        )
        let searchResidualArm = try XCTUnwrap(
            searchExpansion.components(separatedBy: "case .failure(.migrationRequired), .failure(.keychainLocked):").dropFirst().first,
            "expandFromSearch must handle unrecovered keychain-locked / migration failures explicitly."
        )
        XCTAssertTrue(
            (searchResidualArm.components(separatedBy: "case .").first ?? "").contains("applyCopyResult(result"),
            "Search expansion must surface an unrecovered keychain-locked / migration failure, not drop it."
        )
        let paletteCopy = try XCTUnwrap(copyCommandBody.range(of: "clipboardCopyRouter.copy(.userText("))
        let paletteUsage = try XCTUnwrap(copyCommandBody.range(of: "CommandUsageStatsStore.shared.recordUsage("))
        XCTAssertLessThan(
            paletteCopy.lowerBound,
            paletteUsage.lowerBound,
            "A palette command copy is counted as a use only after the clipboard write succeeded."
        )

        let directCopyResultCallers = try sourceFilesContaining(".copyResult(")
            .filter { $0.hasPrefix("Sources/DevTypeAppCore/") }
        XCTAssertEqual(
            directCopyResultCallers,
            [],
            "DevTypeAppCore must route copies through ClipboardCopyRouter rather than calling SecretClipboard.copyResult directly."
        )

        let directCopyCallers = try sourceFilesContaining("SecretClipboard.shared.copy(")
            .filter { $0.hasPrefix("Sources/DevTypeAppCore/") }
        XCTAssertEqual(
            directCopyCallers,
            [],
            "DevTypeAppCore must not bypass ClipboardCopyRouter via SecretClipboard.shared.copy."
        )

        let router = try source("Sources/ExpanderEngine/Engine/ClipboardCopyRouter.swift")
        XCTAssertTrue(
            router.contains("secretClipboard.copyResult("),
            "ClipboardCopyRouter must dispatch .secret requests to SecretClipboard.copyResult."
        )
        XCTAssertTrue(
            router.contains("pasteboardBroker.writeUserClipboardString("),
            "ClipboardCopyRouter must dispatch .userText requests to PasteboardBroker.writeUserClipboardString."
        )
        XCTAssertTrue(
            router.contains("pasteboardBroker.writeUserClipboardImage("),
            "ClipboardCopyRouter must dispatch .userImage requests to PasteboardBroker.writeUserClipboardImage."
        )
        XCTAssertTrue(
            router.contains("secretClipboard.reconcileSupersededOwnership("),
            "A user copy must reconcile superseded secret ownership without going through the clear path."
        )
        XCTAssertFalse(
            router.contains("clearIfStillOurs("),
            "The router must never reach the pasteboard-clearing path after a user copy."
        )
    }

    /// The toast must never become key or activate the app — that is the whole reason it exists.
    func testToastNeverTakesFocus() throws {
        let toast = try source("Sources/DevTypeAppCore/ToastPanel.swift")
        XCTAssertTrue(toast.contains("override var canBecomeKey: Bool { false }"))
        XCTAssertTrue(toast.contains("override var canBecomeMain: Bool { false }"))
        XCTAssertTrue(
            toast.contains("DTOrderFrontRegardlessCatchingException"),
            "Shown without activating; ordering must go through the non-activating ObjC catch."
        )
        XCTAssertFalse(
            toast.contains("makeKeyAndOrderFront"),
            "Shown without activating; `makeKeyAndOrderFront` would pull focus."
        )
        XCTAssertFalse(
            toast.contains("NSApp.activate"),
            "Activating for a confirmation is exactly the bug the toast replaces."
        )
    }

    /// The voice HUD sits over the field receiving dictation. Automatic presentation
    /// must remain non-activating and non-key during live dictation, only allowing
    /// key focus when explicitly focused or in focus-eligible terminal states.
    func testVoiceHUDNeverTakesFocus() throws {
        let hud = try source("Sources/DevTypeAppCore/VoiceHUDPanel.swift")
        XCTAssertTrue(
            hud.contains("override var canBecomeKey: Bool { isExplicitFocusActive || isTerminalState }"),
            "The HUD override must gate key focus so live dictation never loses the target field."
        )
        XCTAssertTrue(
            hud.contains("override var canBecomeMain: Bool { false }"),
            "The HUD override must refuse main, or dictation loses the target field."
        )
        XCTAssertTrue(
            hud.contains("DTOrderFrontRegardlessCatchingException"),
            "Shown without activating; ordering must go through the non-activating ObjC catch."
        )
        XCTAssertFalse(
            hud.contains("makeKeyAndOrderFront"),
            "Shown without activating; `makeKeyAndOrderFront` would pull focus."
        )
        XCTAssertFalse(
            hud.contains("NSApp.activate"),
            "Activating for the HUD steals the field that is receiving dictation."
        )
    }

    // MARK: - Preferences must behave like one coherent surface

    /// Hidden scroll views can acquire a non-zero clip origin while Auto Layout sizes their
    /// documents. Without a first-presentation reset, long panes (notably Voice and AI) open in
    /// the middle and hide their primary enablement/status controls above the viewport.
    func testPreferencesTabsStartAtTheTopOnFirstPresentation() throws {
        let preferences = try PreferencesSource.read()

        XCTAssertTrue(
            preferences.contains("tabsShownAtLeastOnce.insert(tab).inserted"),
            "Each Preferences tab must distinguish its first presentation from later returns."
        )
        XCTAssertTrue(
            preferences.contains("scroll.contentView.scroll(to: .zero)"),
            "A newly revealed Preferences pane must explicitly reset its flipped document to y=0."
        )
        XCTAssertTrue(
            preferences.contains("scroll.reflectScrolledClipView(scroll.contentView)"),
            "The scroller must be synchronized after resetting the clip view."
        )
    }

    /// The Home dashboard is itself an `NSScrollView`, but Preferences embeds its view in a
    /// constraint-managed pane host. Leaving the outer scroll view's autoresizing mask enabled
    /// adds a second set of constraints at that seam and can collapse every preferences pane.
    func testEmbeddedHomePreferencesPaneDisablesAutoresizingMaskConstraints() throws {
        let home = try source("Sources/DevTypeAppCore/HomeViewController.swift")
        let preferences = try PreferencesSource.read()

        XCTAssertTrue(
            home.contains("scroll.translatesAutoresizingMaskIntoConstraints = false"),
            "The Home scroll view must be constraint-managed before Preferences embeds it."
        )
        XCTAssertTrue(
            preferences.contains("homeView.translatesAutoresizingMaskIntoConstraints = false"),
            "The Preferences pane host must explicitly own the embedded Home view's constraints."
        )
    }

    /// Every list-shaped preference needs the same in-context empty state. A label below a fixed
    /// 110-point table leaves a large blank box that looks broken, and the macro table previously
    /// had no empty message at all.
    func testPreferencesListsUseTheSharedEmptyStateContainer() throws {
        let preferences = try PreferencesSource.read()
        let uses = preferences.components(separatedBy: "makeTableArea(").count - 1

        XCTAssertEqual(
            uses,
            5,
            "Four list/table cards plus the helper declaration must flow through makeTableArea."
        )
        // The AI allowlist uses the shared AppListEditorView (PR #67), which owns the same
        // in-context empty state through its emptyMessage. Muted Apps (General) became
        // per-app rules in AppRulesEditorView (1f23c7a49), with its own empty state.
        XCTAssertEqual(
            preferences.components(separatedBy: "AppListEditorView(").count - 1,
            1,
            "The AI allowlist must use the shared app-list editor."
        )
        XCTAssertEqual(
            preferences.components(separatedBy: "emptyMessage: loc.s(").count - 1,
            1,
            "The app-list editor must pass an empty-state message."
        )
        XCTAssertEqual(
            preferences.components(separatedBy: "appRulesEditor = AppRulesEditorView(").count - 1,
            1,
            "General must keep muted apps reachable through the app-rules editor."
        )
        XCTAssertTrue(
            preferences.contains("\"prefs.general.appRules.empty\""),
            "The app-rules editor must explain its empty state too."
        )
        XCTAssertTrue(
            preferences.contains("macroEmptyLabel"),
            "Hotkey Macros must explain its empty state just like the other preference lists."
        )
    }

    /// macOS settings rows read left-to-right as label then control. Keeping the switch on the
    /// leading edge while popups sit on the trailing edge made adjacent cards feel unrelated and
    /// made long Voice labels harder to scan.
    func testPreferencesToggleRowsAlignLabelsLeadingAndSwitchesTrailing() throws {
        let preferences = try PreferencesSource.read()
        guard let start = preferences.range(of: "func makeToggleRow("),
              let end = preferences.range(of: "\n    func", range: start.upperBound..<preferences.endIndex)
        else {
            return XCTFail("makeToggleRow no longer has the shape this contract describes.")
        }
        let body = String(preferences[start.upperBound..<end.lowerBound])

        XCTAssertTrue(body.contains("label.leadingAnchor.constraint(equalTo: row.leadingAnchor)"))
        XCTAssertTrue(body.contains("toggle.trailingAnchor.constraint(equalTo: row.trailingAnchor)"))
        XCTAssertFalse(
            body.contains("toggle.leadingAnchor.constraint(equalTo: row.leadingAnchor)"),
            "Switches belong at the trailing edge of a full-width settings row."
        )
    }

    /// Speech recognizers and transcript-cleanup LLMs answer different questions, but their
    /// inventory does not need the data-table treatment intended for user-authored mappings.
    func testVoicePreferencesSeparatesSpeechModelsFromCleanupModels() throws {
        let preferences = try PreferencesSource.read()

        XCTAssertTrue(
            preferences.contains("makeVoiceRecognitionModelInventory"),
            "Voice Preferences must keep speech models visible in a compact inventory."
        )
        XCTAssertFalse(
            preferences.contains("voiceRecognitionModelsTable"),
            "The table treatment belongs to vocabulary and trigger mappings, not model inventory."
        )
        XCTAssertTrue(
            preferences.contains("prefs.voice.cleanupModels"),
            "Local chat models must be labeled as transcript-cleanup models, not speech models."
        )
        XCTAssertFalse(
            preferences.contains("Available Speech / Cleanup Models"),
            "A combined label falsely presents chat-only models as speech recognizers."
        )
    }

    func testVoiceVocabularyAndTriggersUseNamedTableColumns() throws {
        let preferences = try PreferencesSource.read()

        XCTAssertTrue(preferences.contains("configureVoiceDictionaryTable"))
        XCTAssertTrue(preferences.contains("voiceDictSpoken"))
        XCTAssertTrue(preferences.contains("voiceDictReplacement"))
        XCTAssertTrue(preferences.contains("configureVoiceTriggersTable"))
        XCTAssertTrue(preferences.contains("voiceTriggerPhrase"))
        XCTAssertTrue(preferences.contains("voiceTriggerAction"))
    }

    func testImportPreviewCancellationReleasesTheInProgressGuard() throws {
        let preview = try source("Sources/DevTypeAppCore/SnippetImportPreviewSheet.swift")

        XCTAssertTrue(
            preview.contains("onCancel: (() -> Void)? = nil"),
            "The preview must expose a cancellation callback so the flow can release its guard."
        )
        XCTAssertTrue(
            preview.contains("override func viewWillDisappear()")
                && preview.contains("finishCancelledIfNeeded()"),
            "Closing the title-bar window must release the import guard just like Cancel."
        )
        XCTAssertTrue(
            preview.contains("static let selectableModes: [SnippetImportMode] = [.merge, .skipConflicts, .intoNewGroup]")
                && preview.contains("let mode = selectedMode"),
            "Skip Conflicting must use the non-destructive store mode."
        )
    }

    func testVoiceCancellationReachesTheReducerBeforeInvalidatingGeneration() throws {
        let coordinator = try source("Sources/ExpanderEngine/Voice/Session/VoiceSessionCoordinator.swift")
        guard let start = coordinator.range(of: "public func cancelSession() async"),
              let end = coordinator.range(of: "\n    private func processEvent", range: start.upperBound..<coordinator.endIndex)
        else {
            return XCTFail("Could not locate the voice cancellation method.")
        }
        let body = String(coordinator[start.upperBound..<end.lowerBound])

        guard let cancel = body.range(of: "processEvent(.cancel, generation: generation)") else {
            return XCTFail("Voice cancellation must pass through the reducer.")
        }
        XCTAssertTrue(
            body.contains("let generation = state.snapshot.generation"),
            "Cancellation must use the state generation before invalidating the task bag."
        )
        XCTAssertFalse(
            body[..<cancel.lowerBound].contains("advanceGenerationAndCancelAll"),
            "Advancing the task bag before `.cancel` makes the reducer reject its own event as stale."
        )
    }

    func testVoiceCleanupCancelsLiveRecognitionBeforeDroppingItsHandle() throws {
        let coordinator = try source("Sources/ExpanderEngine/Voice/Session/VoiceSessionCoordinator.swift")
        guard let cleanup = coordinator.range(of: "case .cleanupResources:"),
              let next = coordinator.range(of: "\n            case .deliverTranscript", range: cleanup.upperBound..<coordinator.endIndex)
        else {
            return XCTFail("Could not locate the voice cleanup command.")
        }
        let body = String(coordinator[cleanup.upperBound..<next.lowerBound])
        guard let cancel = body.range(of: "liveStream?.cancel()"),
              let drop = body.range(of: "liveStream = nil") else {
            return XCTFail("Cleanup must explicitly cancel and then release live recognition.")
        }
        XCTAssertLessThan(
            body.distance(from: body.startIndex, to: cancel.lowerBound),
            body.distance(from: body.startIndex, to: drop.lowerBound),
            "Live recognition must be cancelled before its last strong handle is dropped."
        )
    }

    func testVoiceProtocolFailureUsesTheTerminalCleanupCommandPath() throws {
        let coordinator = try source("Sources/ExpanderEngine/Voice/Session/VoiceSessionCoordinator.swift")
        guard let failure = coordinator.range(of: "case .failure(let error):"),
              let next = coordinator.range(
                  of: "\n    private func armWatchdog",
                  range: failure.upperBound..<coordinator.endIndex
              ) else {
            return XCTFail("Could not locate the voice reducer failure branch.")
        }
        let body = String(coordinator[failure.upperBound..<next.lowerBound])

        XCTAssertTrue(body.contains("state.failure = fail"))
        XCTAssertTrue(body.contains(".persistManifest(phase: .failed(fail))"))
        XCTAssertTrue(body.contains(".cleanupResources"))
    }

    /// The invariant these used to check per-file — never index an empty
    /// `applicationSupportDirectory` result — now has one owner, so it is checked there and
    /// the whole tree is checked for a second resolution that could reintroduce the unsafe
    /// form. That is strictly more than the three named files this replaces
    /// (`VoiceDiagnosticsRecorder`, `AppMuteStore`, `SnippetStore`), which between them
    /// covered three of the seven places that resolved the directory.
    func testDefaultSupportPathsDoNotIndexAnEmptyApplicationSupportResult() throws {
        let owner = try source("Sources/ExpanderEngine/Models/SupportDirectory.swift")

        XCTAssertTrue(owner.contains(".first ?? FileManager.default.temporaryDirectory"),
                      "an empty search result must fall back, never be indexed")
        XCTAssertFalse(owner.contains(".first!"))
        XCTAssertFalse(owner.contains("[0]"))
    }

    func testOnlySupportDirectoryResolvesTheApplicationSupportPath() throws {
        let sourcesRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Sources", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(at: sourcesRoot, includingPropertiesForKeys: nil) else {
            return XCTFail("Could not enumerate Sources.")
        }

        var offenders: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            if url.lastPathComponent == "SupportDirectory.swift" { continue }
            let body = try String(contentsOf: url, encoding: .utf8)
            if body.contains("applicationSupportDirectory") {
                offenders.append(url.lastPathComponent)
            }
        }

        XCTAssertEqual(
            offenders, [],
            "resolve the support directory through SupportDirectory; a second copy is how "
            + "the unsafe `.first!` form comes back"
        )
    }

    func testAudioBufferPoolBoundsExternalConfigurationBeforeAllocating() throws {
        let pool = try source("Sources/ExpanderEngine/Voice/Audio/AudioBufferPool.swift")
        XCTAssertTrue(pool.contains("let requestedCapacity = min(max(Self.minimumCapacity, capacity), Self.maximumCapacity)"))
        XCTAssertTrue(pool.contains("multipliedReportingOverflow"))
        XCTAssertTrue(pool.contains("Self.maximumChunkByteSize"))
    }

    func testVoiceHUDPlacementSurvivesAHeadlessDisplayState() throws {
        let hud = try source("Sources/DevTypeAppCore/VoiceHUDPanel.swift")

        XCTAssertTrue(hud.contains("private func screenForPlacement() -> NSScreen?"))
        XCTAssertTrue(hud.contains("NSScreen.main ?? NSScreen.screens.first"))
        XCTAssertFalse(hud.contains("NSScreen.screens[0]"))
    }

    /// `setPendingConflicts` stored then notified on the calling thread. That cannot be
    /// wired: `loadGroupsUnlocked` already holds `lock`, and `reloadFromDisk` notifies from
    /// `coalesceQueue`. Conflict mutations persist through `storePendingConflicts` and fire
    /// `notifyConflictListeners` on the main queue.
    func testSnippetStoreHasNoSynchronousSetPendingConflictsDuplicate() throws {
        let store = try source("Sources/ExpanderEngine/Models/SnippetStore.swift")
        XCTAssertFalse(
            store.contains("func setPendingConflicts("),
            "A leftover setter that notifies off-main cannot be the conflict listener path"
        )
        XCTAssertTrue(
            store.contains("func storePendingConflicts("),
            "Conflict snapshots still persist through storePendingConflicts"
        )
        XCTAssertTrue(
            store.contains("func notifyConflictListeners()"),
            "Conflict observers still fire through notifyConflictListeners"
        )
        XCTAssertTrue(
            store.contains("self.notifyConflictListeners()"),
            "resolveConflicts must hop to main and notify after releasing the mutation lock"
        )
    }

    /// Map `unwired_candidates` listed this one-shot. It is not imported, not invoked, and
    /// hardcodes a personal Gemini brain path. Icon assets live under `docs/assets/`.
    func testOneShotOpenCVBackgroundRemovalScriptIsNotShipped() {
        let url = Self.repoRoot.appendingPathComponent("Scripts/remove_bg_opencv.py")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: url.path),
            "Scripts/remove_bg_opencv.py was an unwired GrabCut one-shot, not a product tool"
        )
    }

    func testPublicOSLogNeverInterpolatesFreeFormErrorDescriptions() throws {
        let sourcesRoot = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Sources", isDirectory: true)
        let enumerator = FileManager.default.enumerator(
            at: sourcesRoot,
            includingPropertiesForKeys: nil
        )
        var offenders: [String] = []
        while let file = enumerator?.nextObject() as? URL {
            guard file.pathExtension == "swift" else { continue }
            let contents = try String(contentsOf: file, encoding: .utf8)
            if contents.range(
                of: #"(?:localizedDescription|String\(describing:\s*(?:error|outcome)\))\s*,\s*privacy:\s*\.public"#,
                options: .regularExpression
            ) != nil {
                offenders.append(file.path.replacingOccurrences(
                    of: sourcesRoot.deletingLastPathComponent().path + "/",
                    with: ""
                ))
            }
        }

        XCTAssertEqual(
            offenders,
            [],
            "Free-form error prose can contain paths, provider bodies, or user content; log typed metadata instead: \(offenders)"
        )
    }

    func testEncryptedVaultExportRequiresBiometricGateAndLibraryExporterExcludesSecrets() throws {
        let flow = Self.strippingComments(
            try source("Sources/DevTypeAppCore/SecretVaultFlow.swift")
        )
        let authorizeBody = try SourceTree.functionBody("static func authorizeExport(", in: flow)
        XCTAssertTrue(
            authorizeBody.contains("gate.invalidate()"),
            "Full-vault export must invalidate any standing reuse window before prompting"
        )
        XCTAssertTrue(
            authorizeBody.contains("gate.authorize("),
            "Full-vault export must authorize via BiometricGate"
        )

        let beginExportBody = try SourceTree.functionBody("static func beginExport(", in: flow)
        let authCall = try XCTUnwrap(
            beginExportBody.range(of: "authorizeExport("),
            "beginExport must gate behind BiometricGate via authorizeExport"
        )
        let panelCall = try XCTUnwrap(
            beginExportBody.range(of: "presentExportSavePanel("),
            "beginExport must only present export save panel after authorization"
        )
        XCTAssertLessThan(
            authCall.lowerBound,
            panelCall.lowerBound,
            "BiometricGate authorization must happen before any secret values are read or exported"
        )
        XCTAssertFalse(
            beginExportBody.contains("SecretVaultBackup.exportVault("),
            "Secret values must not be read directly inside beginExport before authorization"
        )

        // Plaintext library exports must continue to exclude all secret records and values.
        let exporter = Self.strippingComments(
            try source("Sources/DevTypeAppCore/LibraryExporter.swift")
        )
        XCTAssertFalse(
            exporter.contains("SecretStore"),
            "LibraryExporter must never touch SecretStore"
        )
        XCTAssertFalse(
            exporter.contains("loadSecrets("),
            "LibraryExporter must never read secret records into plaintext exports"
        )
        XCTAssertFalse(
            exporter.contains("SecretVaultBackup"),
            "LibraryExporter must remain completely separate from encrypted vault backups"
        )
    }

    func testSingleSpeechSynthesizerOwnerAndNoNSSpeechSynthesizerInSources() throws {
        let legacyOwners = try sourceFilesContaining("NSSpeechSynthesizer")
        XCTAssertEqual(
            legacyOwners,
            [],
            "Production code must never instantiate or reference NSSpeechSynthesizer; route speech through VoiceSpeechController and SpeechSynthesisCoordinator: \(legacyOwners)"
        )

        let avInstantiators = try sourceFilesContaining("AVSpeechSynthesizer(")
        XCTAssertEqual(
            avInstantiators,
            ["Sources/ExpanderEngine/Voice/Synthesis/SpeechSynthesisBackend.swift"],
            "AVSpeechSynthesizerBackend must be the sole AVSpeechSynthesizer owner in Sources/: \(avInstantiators)"
        )

        let avDelegates = try sourceFilesContaining("AVSpeechSynthesizerDelegate")
        XCTAssertEqual(
            avDelegates,
            ["Sources/ExpanderEngine/Voice/Synthesis/SpeechSynthesisBackend.swift"],
            "No production file outside AVSpeechSynthesizerBackend may conform to AVSpeechSynthesizerDelegate: \(avDelegates)"
        )
    }

    func testSpeechSurfacesAndDictationHandoffRouteThroughVoiceSpeechController() throws {
        let appDelegate = try source("Sources/DevTypeAppCore/AppDelegate.swift")
        XCTAssertTrue(
            appDelegate.contains("var speechController: SpeechPlaybackControlling = VoiceSpeechController.shared"),
            "AppDelegate.speechController must default to VoiceSpeechController.shared"
        )
        let launchBody = try SourceTree.functionBody("func applicationDidFinishLaunching(", in: appDelegate)
        XCTAssertTrue(
            launchBody.contains("bindSpeechController()"),
            "Launch must mirror speech playback into the menu-bar speaking status"
        )
        let terminateBody = try SourceTree.functionBody("func applicationWillTerminate(", in: appDelegate)
        XCTAssertTrue(terminateBody.contains("speechController.removeStateObserver(speechObserverToken)"))

        // One VoiceOver announcement per pause or resume: VoiceHUDPanel announces the
        // controller's .paused / .speaking state, so the menu, palette and hotkey path must not.
        let menu = try source("Sources/DevTypeAppCore/AppDelegate+Menu.swift")
        let togglePauseBody = try SourceTree.functionBody("@objc func togglePauseSpeaking(", in: menu)
        XCTAssertFalse(
            togglePauseBody.contains("DevTypeAccessibility.announce"),
            "togglePauseSpeaking must leave the pause/resume announcement to VoiceHUDPanel"
        )
        let hud = try source("Sources/DevTypeAppCore/VoiceHUDPanel.swift")
        XCTAssertTrue(hud.contains("announceIfChanged(.paused, message: statusText"))

        let snippetEditor = try source("Sources/DevTypeAppCore/SnippetEditorSheet.swift")
        XCTAssertTrue(
            snippetEditor.contains("speechController: SpeechPlaybackControlling = VoiceSpeechController.shared"),
            "SnippetEditorController must default to VoiceSpeechController.shared"
        )

        let prefs = try source("Sources/DevTypeAppCore/Preferences/PreferencesViewController.swift")
        XCTAssertTrue(
            prefs.contains("VoiceSpeechController.shared.makePreviewSynthesizer()"),
            "PreferencesViewController must default to the coordinator-backed HUD-suppressed preview synthesizer"
        )

        let preferencesWindow = try source("Sources/DevTypeAppCore/PreferencesWindowController.swift")
        XCTAssertTrue(
            preferencesWindow.contains("VoiceSpeechController.shared.makePreviewSynthesizer()"),
            "PreferencesWindowController must hand the Preferences pane the HUD-suppressed preview synthesizer"
        )
        XCTAssertFalse(
            preferencesWindow.contains("AVSpeechOutputService()"),
            "A bare AVSpeechOutputService preview bypasses VoiceSpeechController's HUD suppression and observers"
        )

        let voicePrefs = try source("Sources/DevTypeAppCore/Preferences/Voice/VoicePreferencesViewController.swift")
        XCTAssertTrue(
            voicePrefs.contains("VoiceSpeechController.shared.makePreviewSynthesizer()"),
            "VoicePreferencesViewController must default to the coordinator-backed HUD-suppressed preview synthesizer"
        )
        let voicePrefsSpeechOutput = try source("Sources/DevTypeAppCore/Preferences/Voice/VoicePreferences+SpeechOutput.swift")
        // #231 routes the picker through VoiceResolutionPolicy, whose admittedDescriptors applies
        // OnDeviceVoiceFilter.admittedVoices before quality ranking.
        XCTAssertTrue(
            voicePrefsSpeechOutput.contains("VoiceResolutionPolicy.shared.admittedDescriptors("),
            "Voice Preferences must filter its voice picker through OnDeviceVoiceFilter (via VoiceResolutionPolicy)"
        )

        let dictation = try source("Sources/DevTypeAppCore/VoiceDictationController.swift")
        // #212 moved the three entry points onto one path: beginDictationAttempt awaits the
        // speech handoff and only then calls startDictation, and the entry points reach it
        // (directly or via beginDictationIfIdle) without calling startDictation themselves.
        let attempt = try SourceTree.functionBody("private func beginDictationAttempt(", in: dictation)
        let handoff = try XCTUnwrap(
            attempt.range(of: "await self.performSpeechHandoff()"),
            "beginDictationAttempt must invoke and await performSpeechHandoff() before starting dictation"
        )
        let start = try XCTUnwrap(
            attempt.range(of: "self.startDictation("),
            "beginDictationAttempt must start dictation after speech handoff completes"
        )
        XCTAssertLessThan(
            handoff.lowerBound,
            start.lowerBound,
            "beginDictationAttempt must await performSpeechHandoff() before calling startDictation"
        )
        let ifIdle = try SourceTree.functionBody("private func beginDictationIfIdle(", in: dictation)
        XCTAssertTrue(ifIdle.contains("beginDictationAttempt("))
        for (signature, route) in [
            ("public func toggleDictation(", "beginDictationAttempt("),
            ("public func startHoldDictation(", "beginDictationIfIdle("),
            ("public func startHandsFreeDictation(", "beginDictationIfIdle(")
        ] {
            let body = try SourceTree.functionBody(signature, in: dictation)
            XCTAssertTrue(body.contains(route), "\(signature) must start through the handoff-awaiting path")
            XCTAssertFalse(
                body.contains("startDictation("),
                "\(signature) must not call startDictation before the speech handoff"
            )
        }
    }

    // `testVoiceAsyncCaptureTasksRejectCancellationAndStaleGenerations` lived here. It counted
    // `isCurrentGeneration` / `Task.checkCancellation` tokens inside the `.startAudioCapture`
    // and `.finalizeAudioCapture` switch cases to assert that a superseded session tears the
    // microphone back down and that cancellation is not reported as a device failure.
    //
    // Both rules are now enforced by `VoiceCaptureRaceTests`, which runs the code against a
    // capture double instead of reading it: it retires the generation *while* `startCapture` is
    // in flight and asserts the microphone is actually released. That is strictly stronger —
    // the token count passed on any arrangement of the right substrings, and would have stayed
    // green if a guard checked the wrong generation or sat after the call it was meant to
    // precede. Deleted rather than kept alongside, so there is one owner of the rule; keeping
    // it would also have failed purely because the bodies moved into named methods.


    /// One vault reset flow in the app (#248 banner, #249 sync details, #249 preferences): every
    /// button goes through `SecretVaultFlow.beginReset`, so there is one confirmation text and one
    /// place that decides what a reset may destroy.
    func testDevTypeAppCoreResetsTheVaultOnlyThroughSecretVaultFlow() throws {
        let appCore = SourceTree.root.appendingPathComponent("Sources/DevTypeAppCore")
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: appCore, includingPropertiesForKeys: nil))
        var callers: [String] = []
        for case let url as URL in enumerator where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            if text.contains(".resetVault()") { callers.append(url.lastPathComponent) }
        }
        XCTAssertEqual(callers, ["SecretVaultFlow.swift"])
    }

    /// Snippet Manager accessibility contracts: alert banners conform to `AccessibleAlertBanner`,
    /// context menus fall back to `selectedRow`, inline inspector errors use `InlineValidationFeedback`,
    /// and mutations/Undo/Redo/inspector toggles route through `SnippetManagerAccessibilityCoordinator`.
    func testSnippetManagerAccessibilityContracts() throws {
        let support = try source("Sources/DevTypeAppCore/AccessibilitySupport.swift")
        XCTAssertTrue(support.contains("protocol AccessibleAlertBanner: NSView"))
        XCTAssertTrue(support.contains("var focusableBannerControls: [NSView] { get }"))
        XCTAssertTrue(support.contains("var bannerAnnouncementText: String? { get }"))

        let health = try source("Sources/DevTypeAppCore/LibraryHealth.swift")
        XCTAssertTrue(
            health.contains("final class LibraryHealthBannerView: NSView, AccessibleAlertBanner"),
            "LibraryHealthBannerView must conform to AccessibleAlertBanner."
        )

        let inspector = try source("Sources/DevTypeAppCore/SnippetInspectorPaneController.swift")
        XCTAssertTrue(
            inspector.contains("final class InspectorConflictBannerView: ThemedSurfaceView, AccessibleAlertBanner"),
            "Inspector external conflict banner must conform to AccessibleAlertBanner."
        )
        XCTAssertTrue(
            inspector.contains("InlineValidationFeedback("),
            "SnippetInspectorPaneController must use InlineValidationFeedback instead of raw error label updates."
        )
        XCTAssertTrue(
            inspector.contains("externalConflictBanner.focusableBannerControls"),
            "SnippetInspectorPaneController.keyLoopControls must read focusableBannerControls from externalConflictBanner."
        )

        let groupActions = try source("Sources/DevTypeAppCore/SnippetManagerViewController+GroupActions.swift")
        XCTAssertTrue(
            groupActions.contains("groupOutline.clickedRow >= 0 ? groupOutline.clickedRow : groupOutline.selectedRow"),
            "buildGroupContextMenu must fall back to selectedRow when clickedRow is -1."
        )
        XCTAssertTrue(
            groupActions.contains("tableView.clickedRow >= 0 ? tableView.clickedRow : tableView.selectedRow"),
            "buildSnippetContextMenu must fall back to selectedRow when clickedRow is -1."
        )

        let state = try source("Sources/DevTypeAppCore/SnippetManagerViewController+State.swift")
        XCTAssertTrue(
            state.contains("healthBanner.focusableBannerControls"),
            "focusSections() must include healthBanner.focusableBannerControls."
        )
        XCTAssertTrue(
            state.contains("accessibilityCoordinator.syncAlertBanner(healthBanner)"),
            "applyHealth must route healthBanner announcements through SnippetManagerAccessibilityCoordinator."
        )
        XCTAssertTrue(
            state.contains("accessibilityCoordinator.announceInspectorVisibilityChanged("),
            "toggleInspector must announce visibility transitions through SnippetManagerAccessibilityCoordinator."
        )

        let mutation = try source("Sources/DevTypeAppCore/SnippetManagerViewController+Mutation.swift")
        XCTAssertTrue(
            mutation.contains("accessibilityCoordinator.announceMutation("),
            "Committed mutations and Undo/Redo must announce through SnippetManagerAccessibilityCoordinator."
        )

        let table = try source("Sources/DevTypeAppCore/SnippetManagerViewController+Table.swift")
        XCTAssertTrue(
            table.contains("SnippetManagerAccessibilityCoordinator.SidebarRowSemantics.descriptor("),
            "Sidebar rows must derive accessibility descriptors from SidebarRowSemantics."
        )
    }

}
