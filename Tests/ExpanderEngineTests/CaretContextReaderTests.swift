import ApplicationServices
import XCTest
@testable import ExpanderEngine

final class CaretContextReaderTests: XCTestCase {
    private static let sourcePID: pid_t = 5_151

    private func assertRange(
        _ range: CFRange?,
        _ location: CFIndex,
        _ length: CFIndex,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let range else {
            return XCTFail("expected CFRange(\(location), \(length)), got nil", file: file, line: line)
        }
        XCTAssertEqual(range.location, location, "location", file: file, line: line)
        XCTAssertEqual(range.length, length, "length", file: file, line: line)
    }

    // MARK: - Collapsed Range vs Non-Empty Selection Contract

    func testCollapsedCaretRangeAcceptsZeroLengthAndKeepsSelectionRangeStrict() throws {
        var collapsed = CFRange(location: 42, length: 0)
        let collapsedValue = try XCTUnwrap(AXValueCreate(.cfRange, &collapsed))
        assertRange(SelectionReader.collapsedCaretRange(from: collapsedValue), 42, 0)
        XCTAssertFalse(
            SelectionReader.isUsableSelectedRange(collapsedValue),
            "Selection replacement must remain strict and reject collapsed length == 0 ranges"
        )

        var selected = CFRange(location: 10, length: 5)
        let selectedValue = try XCTUnwrap(AXValueCreate(.cfRange, &selected))
        XCTAssertNil(
            SelectionReader.collapsedCaretRange(from: selectedValue),
            "Non-empty selections must not be treated as collapsed carets"
        )
        XCTAssertTrue(SelectionReader.isUsableSelectedRange(selectedValue))

        var negative = CFRange(location: -1, length: 0)
        let negativeValue = try XCTUnwrap(AXValueCreate(.cfRange, &negative))
        XCTAssertNil(SelectionReader.collapsedCaretRange(from: negativeValue))
        XCTAssertFalse(SelectionReader.isUsableSelectedRange(negativeValue))
    }

    func testCaretContextRangesClampToDocumentLength() {
        let mid = SelectionReader.caretContextRanges(
            caretLocation: 42,
            totalCharacters: 100,
            preLimit: 500,
            postLimit: 200
        )
        assertRange(mid.pre, 0, 42)
        assertRange(mid.post, 42, 58)

        let largeDoc = SelectionReader.caretContextRanges(
            caretLocation: 1_000,
            totalCharacters: 5_000,
            preLimit: 500,
            postLimit: 200
        )
        assertRange(largeDoc.pre, 500, 500)
        assertRange(largeDoc.post, 1_000, 200)

        let atStart = SelectionReader.caretContextRanges(
            caretLocation: 0,
            totalCharacters: 10,
            preLimit: 500,
            postLimit: 200
        )
        XCTAssertNil(atStart.pre)
        assertRange(atStart.post, 0, 10)

        let atEnd = SelectionReader.caretContextRanges(
            caretLocation: 10,
            totalCharacters: 10,
            preLimit: 500,
            postLimit: 200
        )
        assertRange(atEnd.pre, 0, 10)
        XCTAssertNil(atEnd.post)
    }

    // MARK: - Bounded Range Read & Attributed-String Fallback

    func testReadCaretContextByRangeReadsBoundedWindowsWithoutAXValue() {
        let document = String(repeating: "a", count: 600) + "BEFORE_CARET|AFTER_CARET" + String(repeating: "z", count: 300)
        let nsDocument = document as NSString
        let caretLocation = 600 + "BEFORE_CARET|".count
        var requestedRanges: [CFRange] = []

        let seam = SelectionReader.CaretRangeSeam(
            copyCaretRange: { CFRange(location: caretLocation, length: 0) },
            copyCharacterCount: { nsDocument.length },
            copyStringForRange: { range, attributed in
                guard !attributed else { return nil }
                requestedRanges.append(range)
                return nsDocument.substring(with: NSRange(location: range.location, length: range.length))
            }
        )

        let read = SelectionReader.readCaretContextByRange(
            seam: seam,
            preLimit: 500,
            postLimit: 200,
            deadline: Date().addingTimeInterval(5)
        )

        XCTAssertNotNil(read)
        XCTAssertEqual(read?.provenance, .stringForRange)
        XCTAssertEqual(read?.preCaretText.count, 500)
        XCTAssertTrue(read?.preCaretText.hasSuffix("BEFORE_CARET|") == true)
        XCTAssertEqual(read?.postCaretText.count, 200)
        XCTAssertTrue(read?.postCaretText.hasPrefix("AFTER_CARET") == true)
        XCTAssertEqual(requestedRanges.count, 2)
        XCTAssertEqual(requestedRanges[0].length, 500)
        XCTAssertEqual(requestedRanges[1].length, 200)
    }

    func testReadCaretContextByRangeFallsBackToAttributedStringForRange() {
        let document = "Hello world from DevType" as NSString
        var attributedCalls = 0

        let seam = SelectionReader.CaretRangeSeam(
            copyCaretRange: { CFRange(location: 11, length: 0) },
            copyCharacterCount: { document.length },
            copyStringForRange: { range, attributed in
                guard attributed else { return nil }
                attributedCalls += 1
                return document.substring(with: NSRange(location: range.location, length: range.length))
            }
        )

        let read = SelectionReader.readCaretContextByRange(
            seam: seam,
            preLimit: 500,
            postLimit: 200,
            deadline: Date().addingTimeInterval(5)
        )

        XCTAssertEqual(attributedCalls, 2)
        XCTAssertEqual(read?.preCaretText, "Hello world")
        XCTAssertEqual(read?.postCaretText, " from DevType")
        XCTAssertEqual(read?.provenance, .attributedStringForRange)
    }

    // MARK: - Chromium / Electron Text-Marker Walking Path

    func testReadCaretContextByTextMarkerWalksBoundedWindows() {
        let text = Array("The quick brown fox jumps over the lazy dog")
        let caretIndex = 20 // right before "jumps"

        let seam = SelectionReader.CaretMarkerSeam<Int, ClosedRange<Int>>(
            selectedMarkerRange: { caretIndex...caretIndex },
            startMarker: { $0.lowerBound },
            endMarker: { $0.upperBound },
            markersEqual: { $0 == $1 },
            previousMarker: { marker in marker > 0 ? marker - 1 : nil },
            nextMarker: { marker in marker < text.count ? marker + 1 : nil },
            markerRange: { a, b in min(a, b)...max(a, b) },
            stringForMarkerRange: { range in
                guard range.lowerBound >= 0, range.upperBound <= text.count, range.lowerBound <= range.upperBound else {
                    return nil
                }
                return String(text[range.lowerBound..<range.upperBound])
            }
        )

        let read = SelectionReader.readCaretContextByTextMarker(
            seam: seam,
            preLimit: 500,
            postLimit: 200,
            maxSteps: 64,
            deadline: Date().addingTimeInterval(5)
        )

        XCTAssertEqual(read?.provenance, .textMarkerWalk)
        XCTAssertEqual(read?.preCaretText, "The quick brown fox ")
        XCTAssertEqual(read?.postCaretText, "jumps over the lazy dog")
    }

    func testReadCaretContextByTextMarkerEnforcesStepCap64() {
        let text = Array(repeating: Character("x"), count: 300)
        let caretIndex = 150
        var prevSteps = 0
        var nextSteps = 0

        let seam = SelectionReader.CaretMarkerSeam<Int, ClosedRange<Int>>(
            selectedMarkerRange: { caretIndex...caretIndex },
            startMarker: { $0.lowerBound },
            endMarker: { $0.upperBound },
            markersEqual: { $0 == $1 },
            previousMarker: { marker in
                prevSteps += 1
                return marker > 0 ? marker - 1 : nil
            },
            nextMarker: { marker in
                nextSteps += 1
                return marker < text.count ? marker + 1 : nil
            },
            markerRange: { a, b in min(a, b)...max(a, b) },
            stringForMarkerRange: { range in
                String(text[range.lowerBound..<range.upperBound])
            }
        )

        let read = SelectionReader.readCaretContextByTextMarker(
            seam: seam,
            preLimit: 500,
            postLimit: 200,
            maxSteps: SelectionReader.maxCaretMarkerWalkSteps,
            deadline: Date().addingTimeInterval(5)
        )

        XCTAssertEqual(prevSteps, SelectionReader.maxCaretMarkerWalkSteps)
        XCTAssertEqual(nextSteps, SelectionReader.maxCaretMarkerWalkSteps)
        XCTAssertEqual(read?.preCaretText.count, 64)
        XCTAssertEqual(read?.postCaretText.count, 64)
    }

    func testReadCaretContextByTextMarkerRespectsDeadlineBudget() {
        let text = Array(repeating: Character("a"), count: 200)
        let caretIndex = 100
        var simulatedNow = Date(timeIntervalSince1970: 1_000)
        let deadline = simulatedNow.addingTimeInterval(SelectionReader.caretReadBudgetSeconds)
        var prevSteps = 0

        let seam = SelectionReader.CaretMarkerSeam<Int, ClosedRange<Int>>(
            selectedMarkerRange: { caretIndex...caretIndex },
            startMarker: { $0.lowerBound },
            endMarker: { $0.upperBound },
            markersEqual: { $0 == $1 },
            previousMarker: { marker in
                prevSteps += 1
                // Advance clock by 150 ms per step so 3 steps exhaust the 400 ms budget.
                simulatedNow = simulatedNow.addingTimeInterval(0.15)
                return marker > 0 ? marker - 1 : nil
            },
            nextMarker: { marker in
                simulatedNow = simulatedNow.addingTimeInterval(0.15)
                return marker < text.count ? marker + 1 : nil
            },
            markerRange: { a, b in min(a, b)...max(a, b) },
            stringForMarkerRange: { range in
                String(text[range.lowerBound..<range.upperBound])
            }
        )

        let read = SelectionReader.readCaretContextByTextMarker(
            seam: seam,
            preLimit: 500,
            postLimit: 200,
            maxSteps: 64,
            deadline: deadline,
            now: { simulatedNow }
        )

        XCTAssertLessThan(prevSteps, SelectionReader.maxCaretMarkerWalkSteps)
        XCTAssertEqual(prevSteps, 3)
        XCTAssertNotNil(read)
    }

    // MARK: - Fail-Closed Security Gates

    func testReadCaretContextFailsClosedWhenUntrustedSecureInputMutedOwnProcessOrSecureField() {
        let dummyElement = AXUIElementCreateApplication(Self.sourcePID)
        let bundleID = "com.example.editor"

        func runGateCase(
            pid: pid_t = Self.sourcePID,
            axTrusted: Bool = true,
            secureInput: Bool = false,
            muted: Bool = false,
            secureField: Bool = false
        ) -> (context: SelectionReader.CaretContext?, textReadCount: Int) {
            let muteStore = AppMuteStore(
                fileURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("caret-mute-\(UUID().uuidString).json")
            )
            if muted {
                muteStore.mute(bundleID)
            }
            var textReads = 0
            let platform = SelectionReader.Platform(
                frontmostApp: { .init(pid: pid, bundleID: bundleID) },
                isAXTrusted: { _ in axTrusted },
                canPostEvents: { true },
                isSecureInputActive: { secureInput },
                isElementSecure: { _, _ in secureField },
                isProcessFrontmost: { $0 == pid },
                readElementCaretContext: { _, _, _, _, _ in
                    textReads += 1
                    return .init(preCaretText: "secret", postCaretText: "", provenance: .stringForRange)
                }
            )
            let checker = AXContextChecker(
                settle: AXSettleRetry(
                    delay: 0, isMainThread: { false }, sleep: { _ in }, scheduleOnMain: { _, work in work() }
                ),
                focusProbes: { _ in .init(candidates: [dummyElement], summary: "systemWide:available") },
                manualAccessibilityWrite: { _ in .attributeUnsupported }
            )
            let done = expectation(description: "caret gate")
            var captured: SelectionReader.CaretContext?
            SelectionReader.readCaretContext(
                checker: checker,
                muteStore: muteStore,
                platform: platform
            ) { context in
                captured = context
                done.fulfill()
            }
            wait(for: [done], timeout: 10)
            return (captured, textReads)
        }

        let untrusted = runGateCase(axTrusted: false)
        XCTAssertNil(untrusted.context)
        XCTAssertEqual(untrusted.textReadCount, 0)

        let secureInput = runGateCase(secureInput: true)
        XCTAssertNil(secureInput.context)
        XCTAssertEqual(secureInput.textReadCount, 0)

        let muted = runGateCase(muted: true)
        XCTAssertNil(muted.context)
        XCTAssertEqual(muted.textReadCount, 0)

        let secureField = runGateCase(secureField: true)
        XCTAssertNil(secureField.context)
        XCTAssertEqual(secureField.textReadCount, 0)

        let ownProcess = runGateCase(pid: ProcessInfo.processInfo.processIdentifier)
        XCTAssertNil(ownProcess.context)
        XCTAssertEqual(ownProcess.textReadCount, 0)

        let allowed = runGateCase()
        XCTAssertEqual(allowed.context?.preCaretText, "secret")
        XCTAssertEqual(allowed.context?.bundleID, bundleID)
        XCTAssertEqual(allowed.textReadCount, 1)
    }

    // MARK: - Threading Contract

    func testReadCaretContextRunsFrontmostOnMainAndAXOffMain() {
        let dummyElement = AXUIElementCreateApplication(Self.sourcePID)
        let lock = NSLock()
        var frontmostOnMain = false
        var probesOffMain = false
        var secureCheckOffMain = false
        var caretReadOffMain = false
        var completionOnMain = false

        let platform = SelectionReader.Platform(
            frontmostApp: {
                lock.lock(); frontmostOnMain = Thread.isMainThread; lock.unlock()
                return .init(pid: Self.sourcePID, bundleID: "com.apple.Notes")
            },
            isAXTrusted: { _ in true },
            canPostEvents: { true },
            isSecureInputActive: { false },
            isElementSecure: { _, _ in
                lock.lock(); secureCheckOffMain = !Thread.isMainThread; lock.unlock()
                return false
            },
            isProcessFrontmost: { $0 == Self.sourcePID },
            readElementCaretContext: { _, _, _, _, _ in
                lock.lock(); caretReadOffMain = !Thread.isMainThread; lock.unlock()
                return .init(preCaretText: "hello ", postCaretText: "world", provenance: .stringForRange)
            }
        )
        let checker = AXContextChecker(
            settle: AXSettleRetry(
                delay: 0, isMainThread: { false }, sleep: { _ in }, scheduleOnMain: { _, work in work() }
            ),
            focusProbes: { _ in
                lock.lock(); probesOffMain = !Thread.isMainThread; lock.unlock()
                return .init(candidates: [dummyElement], summary: "systemWide:available")
            },
            manualAccessibilityWrite: { _ in .attributeUnsupported }
        )
        let muteStore = AppMuteStore(
            fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("caret-thread-\(UUID().uuidString).json")
        )

        let done = expectation(description: "caret thread")
        var result: SelectionReader.CaretContext?
        SelectionReader.readCaretContext(
            checker: checker,
            muteStore: muteStore,
            platform: platform
        ) { context in
            completionOnMain = Thread.isMainThread
            result = context
            done.fulfill()
        }
        wait(for: [done], timeout: 10)

        XCTAssertTrue(frontmostOnMain)
        XCTAssertTrue(probesOffMain)
        XCTAssertTrue(secureCheckOffMain)
        XCTAssertTrue(caretReadOffMain)
        XCTAssertTrue(completionOnMain)
        XCTAssertEqual(result?.preCaretText, "hello ")
        XCTAssertEqual(result?.postCaretText, "world")
    }

    func testReadCaretContextBlocksBundlelessProcessInAllowlistModeAndAllowsInDenylistMode() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-caret-bundleless-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ruleStore = AppRuleStore(fileURL: dir.appendingPathComponent("app-rules.json"))
        let muteStore = AppMuteStore(ruleStore: ruleStore)
        let dummyElement = AXUIElementCreateApplication(Self.sourcePID)
        var probeCount = 0

        let platform = SelectionReader.Platform(
            frontmostApp: { .init(pid: Self.sourcePID, bundleID: nil) },
            isAXTrusted: { _ in true },
            canPostEvents: { true },
            isSecureInputActive: { false },
            isElementSecure: { _, _ in false },
            isProcessFrontmost: { $0 == Self.sourcePID },
            readElementCaretContext: { _, _, _, _, _ in
                .init(preCaretText: "before ", postCaretText: "after", provenance: .stringForRange)
            }
        )
        let checker = AXContextChecker(
            settle: AXSettleRetry(
                delay: 0, isMainThread: { false }, sleep: { _ in }, scheduleOnMain: { _, work in work() }
            ),
            focusProbes: { _ in
                probeCount += 1
                return .init(candidates: [dummyElement], summary: "systemWide:available")
            },
            manualAccessibilityWrite: { _ in .attributeUnsupported }
        )

        // Allowlist mode: fail closed before probing AX elements.
        ruleStore.setFilterMode(.onlyListed)
        let blockedDone = expectation(description: "caret blocked in allowlist")
        var blockedResult: SelectionReader.CaretContext?
        SelectionReader.readCaretContext(
            checker: checker,
            muteStore: muteStore,
            platform: platform
        ) { context in
            blockedResult = context
            blockedDone.fulfill()
        }
        wait(for: [blockedDone], timeout: 10)
        XCTAssertNil(blockedResult)
        XCTAssertEqual(probeCount, 0)

        // Denylist mode: bundleless process remains allowed.
        ruleStore.setFilterMode(.allExcept)
        let allowedDone = expectation(description: "caret allowed in denylist")
        var allowedResult: SelectionReader.CaretContext?
        SelectionReader.readCaretContext(
            checker: checker,
            muteStore: muteStore,
            platform: platform
        ) { context in
            allowedResult = context
            allowedDone.fulfill()
        }
        wait(for: [allowedDone], timeout: 10)
        XCTAssertEqual(allowedResult?.preCaretText, "before ")
        XCTAssertEqual(allowedResult?.postCaretText, "after")
        XCTAssertEqual(probeCount, 1)
    }

    // MARK: - AIWritingContext & Pipeline Wiring

    func testAIWritingContextBoundsTextSanitizesURLAndFormatsPromptSection() {
        let longPre = String(repeating: "p", count: 700)
        let longPost = String(repeating: "q", count: 350)
        let caret = SelectionReader.CaretContext(
            preCaretText: longPre,
            postCaretText: longPost,
            bundleID: "com.google.Chrome",
            provenance: .textMarkerWalk
        )
        let context = AIWritingContext(
            caretContext: caret,
            browserURL: "https://user:pass@mail.google.com/mail/u/0/#inbox?token=secret"
        )

        XCTAssertEqual(context.preCaretText?.count, AIWritingContext.maxPreCaretCharacters)
        XCTAssertEqual(context.postCaretText?.count, AIWritingContext.maxPostCaretCharacters)
        XCTAssertEqual(context.browserURL, "https://mail.google.com/mail/u/0/")
        XCTAssertNil(AIWritingContext.sanitizedBrowserURL("file:///Users/dev/secret.txt"))
        XCTAssertNil(AIWritingContext.sanitizedBrowserURL("javascript:alert(1)"))

        let instructions = AITransformPipeline.resolvedInstructions(
            kind: .proofread,
            customInstructions: nil,
            writingContext: context
        )
        XCTAssertTrue(instructions.contains("Active page: https://mail.google.com/mail/u/0/"))
        XCTAssertTrue(instructions.contains("Text before cursor:"))
        XCTAssertTrue(instructions.contains("Text after cursor:"))
        XCTAssertFalse(instructions.contains("token=secret"))
        XCTAssertFalse(instructions.contains("user:pass"))
    }

    func testSelectionMonitorTypedTriggersDefaultRemainsOff() throws {
        let suiteName = "CaretContextReaderTests.monitor.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertFalse(
            defaults.bool(forKey: SelectionMonitor.typedTriggersEnabledDefaultsKey),
            "SelectionMonitor passive caching must remain default off"
        )
    }
}
