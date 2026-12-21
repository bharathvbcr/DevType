import Carbon
import CoreGraphics
import SourceTreeTestSupport
import XCTest
@testable import ExpanderEngine

final class LayoutInputSourceFallbackTests: XCTestCase {
    private func installedLayout(_ id: String) throws -> TISInputSource {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        let list = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource]
        return try XCTUnwrap(list?.first, "\(id) is not installed on this machine")
    }

    private func installedSourceWithoutLayoutData() -> TISInputSource? {
        guard let list = TISCreateInputSourceList(nil, true)?.takeRetainedValue() as? [TISInputSource] else {
            return nil
        }
        return list.first {
            TISGetInputSourceProperty($0, kTISPropertyUnicodeKeyLayoutData) == nil
        }
    }

    func testFallbackResolvesDvorakChordKeysWhenPrimarySourceIsNil() throws {
        let dvorak = try installedLayout("com.apple.keylayout.Dvorak")
        let keyC = LiveKeyboardLayoutProvider.keyCode(
            for: "c",
            from: [{ nil }, { dvorak }],
            modifiers: LiveKeyboardLayoutProvider.chordModifiers
        )
        let keyV = LiveKeyboardLayoutProvider.keyCode(
            for: "v",
            from: [{ nil }, { dvorak }],
            modifiers: LiveKeyboardLayoutProvider.chordModifiers
        )
        XCTAssertEqual(keyC, CGKeyCode(kVK_ANSI_J))
        XCTAssertEqual(keyV, CGKeyCode(kVK_ANSI_Period))
    }

    func testFallbackSkipsInputMethodWithoutUchrDataAndResolvesUnderlyingLayout() throws {
        guard let imeSource = installedSourceWithoutLayoutData() else {
            throw XCTSkip("No installed TISInputSource without kTISPropertyUnicodeKeyLayoutData on this machine")
        }
        let dvorak = try installedLayout("com.apple.keylayout.Dvorak")
        let keyC = LiveKeyboardLayoutProvider.keyCode(
            for: "c",
            from: [{ imeSource }, { dvorak }],
            modifiers: LiveKeyboardLayoutProvider.chordModifiers
        )
        let keyV = LiveKeyboardLayoutProvider.keyCode(
            for: "v",
            from: [{ imeSource }, { dvorak }],
            modifiers: LiveKeyboardLayoutProvider.chordModifiers
        )
        XCTAssertEqual(keyC, CGKeyCode(kVK_ANSI_J))
        XCTAssertEqual(keyV, CGKeyCode(kVK_ANSI_Period))
    }

    func testFallbackReachesThirdASCIICapableSourceWhenFirstTwoLackLayoutData() throws {
        let us = try installedLayout("com.apple.keylayout.US")
        let imeSource = installedSourceWithoutLayoutData()
        let keyC = LiveKeyboardLayoutProvider.keyCode(
            for: "c",
            from: [{ nil }, { imeSource }, { us }],
            modifiers: LiveKeyboardLayoutProvider.chordModifiers
        )
        let keyV = LiveKeyboardLayoutProvider.keyCode(
            for: "v",
            from: [{ nil }, { imeSource }, { us }],
            modifiers: LiveKeyboardLayoutProvider.chordModifiers
        )
        XCTAssertEqual(keyC, CGKeyCode(kVK_ANSI_C))
        XCTAssertEqual(keyV, CGKeyCode(kVK_ANSI_V))
    }

    func testPrimarySourceWithLayoutDataWinsWithoutConsultingFallbacks() throws {
        let dvorak = try installedLayout("com.apple.keylayout.Dvorak")
        let us = try installedLayout("com.apple.keylayout.US")
        var fallbackConsulted = false
        let keyV = LiveKeyboardLayoutProvider.keyCode(
            for: "v",
            from: [
                { dvorak },
                {
                    fallbackConsulted = true
                    return us
                }
            ],
            modifiers: LiveKeyboardLayoutProvider.chordModifiers
        )
        XCTAssertEqual(keyV, CGKeyCode(kVK_ANSI_Period))
        XCTAssertFalse(fallbackConsulted)
    }

    func testLiveProviderResolvesChordKeysOnMainQueue() {
        let provider = LiveKeyboardLayoutProvider()
        XCTAssertNotNil(provider.keyCode(for: "c"))
        XCTAssertNotNil(provider.keyCode(for: "v"))
    }

    func testLiveProviderQueriesLayoutInputSourceBeforeInputSourceAndASCIICapableFallback() throws {
        let source = try SourceTree.text("Sources/ExpanderEngine/Engine/KeyboardLayoutState.swift")
        let method = try SourceTree.functionBody("func keyCode(for targetChar: Character)", in: source)
        let layoutIdx = try XCTUnwrap(method.range(of: "TISCopyCurrentKeyboardLayoutInputSource()")).lowerBound
        let currentIdx = try XCTUnwrap(method.range(of: "TISCopyCurrentKeyboardInputSource()")).lowerBound
        let asciiIdx = try XCTUnwrap(
            method.range(of: "TISCopyCurrentASCIICapableKeyboardLayoutInputSource()")
        ).lowerBound
        XCTAssertTrue(layoutIdx < currentIdx)
        XCTAssertTrue(currentIdx < asciiIdx)
    }
}

final class FunctionKeyAndDeadKeyResetTests: TapEventTestCase {
    private static let allFunctionKeyCodes: [Int] = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5,
        kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15,
        kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
    ]

    private func armLastExpansion() {
        pipeline.recordUndoExpansion(
            .init(
                erasePlan: ErasePlan(text: "ab"),
                injectedText: "expanded",
                triggerText: "abc",
                bundleID: "com.apple.Safari"
            ),
            target: .init(pid: 735, element: nil, range: nil)
        )
        XCTAssertNotNil(pipeline.lastExpansion)
    }

    @discardableResult
    private func deadKey(
        keyCode: Int64 = Int64(kVK_ANSI_E),
        flags: CGEventFlags = .maskAlternate
    ) -> Unmanaged<CGEvent>? {
        let source = CGEventSource(stateID: .privateState)
        guard let event = CGEvent(
            keyboardEventSource: source,
            virtualKey: CGKeyCode(keyCode),
            keyDown: true
        ) else {
            XCTFail("could not construct a dead-key event")
            return nil
        }
        event.flags = flags
        // Explicitly zero the Unicode string so macOS does not synthesize a character from keyCode.
        event.keyboardSetUnicodeString(stringLength: 0, unicodeString: nil)
        event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        event.timestamp = CGEventTimestamp(DispatchTime.now().uptimeNanoseconds)
        return engine.handleTapEvent(type: .keyDown, event: event)
    }

    func testFunctionKeysF1ThroughF20ClassifyAsClearBufferAndResetBuffer() {
        for keyCode in Self.allFunctionKeyCodes {
            XCTAssertEqual(
                KeyClassifier.action(forKeyCode: keyCode),
                .clearBuffer,
                "kVK keyCode \(keyCode) must classify as .clearBuffer"
            )
            XCTAssertTrue(
                EventTapEngine.bufferResetKeyCodes.contains(Int64(keyCode)),
                "bufferResetKeyCodes must include keyCode \(keyCode)"
            )
            XCTAssertTrue(
                EventTapEngine.shouldResetBuffer(flags: [], keyCode: Int64(keyCode)),
                "shouldResetBuffer must return true for keyCode \(keyCode)"
            )
        }
    }

    func testFunctionKeyPressClearsRingBufferDisarmsUndoAndAdvancesRevision() {
        for keyCode in [kVK_F1, kVK_F2, kVK_F12, kVK_F20] {
            engine.resetBuffer()
            type("`sl")
            armLastExpansion()
            let claimed = pipeline.claimOperationForTesting()

            let passed = key("", keyCode: Int64(keyCode)) != nil
            XCTAssertTrue(passed, "function key must pass through to the app")
            XCTAssertEqual(ring, "", "function key \(keyCode) must clear ringBuffer")
            XCTAssertNil(pipeline.lastExpansion, "function key \(keyCode) must disarm lastExpansion")
            XCTAssertFalse(
                pipeline.operationIsCurrentForTesting(claimed.operation, revision: claimed.revision),
                "function key \(keyCode) must move delivery input revision"
            )
            pipeline.cancelCurrentInjection()

            type("m")
            XCTAssertFalse(hasHold, "stale prefix before function key must not complete a trigger")
            XCTAssertEqual(ring, "m")
        }
    }

    func testZeroLengthLiteralDeadKeyDisarmsUndoAdvancesRevisionAndClearsOnChain() {
        type("`sl")
        armLastExpansion()
        let claimed = pipeline.claimOperationForTesting()

        let passed = deadKey() != nil
        XCTAssertTrue(passed, "dead key must pass through to the app")
        XCTAssertEqual(ring, "`sl", "single pending dead key must keep ringBuffer intact for composition")
        XCTAssertNil(pipeline.lastExpansion, "zero-length literal dead key must disarm lastExpansion")
        XCTAssertFalse(
            pipeline.operationIsCurrentForTesting(claimed.operation, revision: claimed.revision),
            "zero-length literal dead key must move delivery input revision"
        )
        pipeline.cancelCurrentInjection()

        // A chained dead key before commit clears the ringBuffer.
        XCTAssertTrue(deadKey() != nil, "chained dead key must pass through to the app")
        XCTAssertEqual(ring, "", "chained zero-length literal dead key must clear ringBuffer")

        type("m")
        XCTAssertFalse(hasHold, "dead-key reset between trigger halves must prevent stale match")
        XCTAssertEqual(ring, "m")
    }

    func testNormalTypingAndZeroLengthBackspaceStillWorkAfterDeadKeyReset() {
        type("`sl")
        _ = deadKey()
        // Backspace during pending dead-key composition cancels it and clears the buffer.
        key("", keyCode: Int64(kVK_Delete))
        XCTAssertEqual(ring, "")

        type("`slx")
        key("", keyCode: Int64(kVK_Delete))
        type("m")
        XCTAssertTrue(hasHold, "normal typing and Backspace editing still match triggers after a dead key")
        XCTAssertEqual(ring, "`slm")
    }
}
