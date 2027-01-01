import ApplicationServices
import XCTest
@testable import ExpanderEngine

/// Verifies synchronous direct AX selected-text write detection (`DeliveryVerifier.verifyDirectAXWrite`)
/// and `AXTextWriter.attemptAXDirectInjection` fallback + capability-store learning.
final class AXDirectInjectionVerificationTests: XCTestCase {

    private final class DirectField {
        var value: String?
        var selectedRange: NSRange?
        var selectedText: String?
        var role: String?
        var lies = false
        var writeError: AXError = .success
        var writeCalls = 0

        init(
            value: String?,
            selectedRange: NSRange? = nil,
            selectedText: String? = nil,
            role: String? = "AXTextArea"
        ) {
            self.value = value
            self.selectedRange = selectedRange
            self.selectedText = selectedText
            self.role = role
        }

        func makeWriter(capabilityStore: AXWriteCapabilityStore) -> AXTextWriter {
            let verifier = DeliveryVerifier(
                access: DeliveryVerifier.TextAccess(
                    focusedElement: { nil },
                    numberOfCharacters: { _ in nil },
                    selectedRange: { _ in self.selectedRange },
                    stringForRange: { _, _ in nil },
                    observation: { element in
                        DeliveryVerifier.FocusedTextObservation(
                            value: self.value,
                            selectedText: self.selectedText,
                            selectedRange: self.selectedRange,
                            target: element
                        )
                    }
                )
            )
            let access = AXTextWriter.ElementAccess(
                role: { _ in self.role },
                selectedRange: { _ in
                    self.selectedRange.map { CFRange(location: $0.location, length: $0.length) }
                },
                setSelectedRange: { _, range in
                    self.selectedRange = NSRange(location: range.location, length: range.length)
                    return .success
                },
                value: { _ in self.value },
                setSelectedText: { _, text in
                    self.writeCalls += 1
                    guard self.writeError == .success else { return self.writeError }
                    guard !self.lies else { return .success }
                    if let current = self.value, let range = self.selectedRange {
                        let ns = current as NSString
                        self.value = ns.replacingCharacters(in: range, with: text)
                        self.selectedRange = NSRange(location: range.location + text.utf16.count, length: 0)
                        self.selectedText = ""
                    }
                    return .success
                },
                selectedText: { _ in self.selectedText }
            )
            return AXTextWriter(verifier: verifier, access: access, capabilityStore: capabilityStore)
        }
    }

    private let element = AXUIElementCreateApplication(getpid())
    private let unseededBundle = "org.devtype.tests.UnseededDirectAXHost"

    // MARK: - DeliveryVerifier.verifyDirectAXWrite

    func testVerifyDirectAXWriteEmptyExpectedTextIsDelivered() {
        let obs = DeliveryObservationFixture.at("hello", 5)
        XCTAssertEqual(
            DeliveryVerifier.verifyDirectAXWrite(expectedText: "", baseline: obs, after: obs),
            .delivered
        )
    }

    func testVerifyDirectAXWriteConfirmedInsertIsDelivered() {
        let before = DeliveryObservationFixture.at("hello ", 6)
        let after = DeliveryObservationFixture.at("hello world", 11)
        XCTAssertEqual(
            DeliveryVerifier.verifyDirectAXWrite(expectedText: "world", baseline: before, after: after),
            .delivered
        )
    }

    func testVerifyDirectAXWriteReadableUnchangedWithSelectedRangeIsUnchanged() {
        let collapsed = DeliveryObservationFixture.at("hello ", 6)
        XCTAssertEqual(
            DeliveryVerifier.verifyDirectAXWrite(expectedText: "world", baseline: collapsed, after: collapsed),
            .unchanged
        )

        let replacingDifferent = DeliveryObservationFixture.at("hello old", 6, 3, selectedText: "old")
        XCTAssertEqual(
            DeliveryVerifier.verifyDirectAXWrite(expectedText: "new", baseline: replacingDifferent, after: replacingDifferent),
            .unchanged
        )
    }

    func testVerifyDirectAXWriteReadableUnchangedWithoutSelectedRangeIsUnchanged() {
        let nilSelection = DeliveryVerifier.FocusedTextObservation(
            value: "hello ",
            selectedText: nil,
            selectedRange: nil,
            target: DeliveryObservationFixture.target
        )
        XCTAssertEqual(
            DeliveryVerifier.verifyDirectAXWrite(expectedText: "world", baseline: nilSelection, after: nilSelection),
            .unchanged
        )

        let differentSelection = DeliveryVerifier.FocusedTextObservation(
            value: "hello old",
            selectedText: "old",
            selectedRange: nil,
            target: DeliveryObservationFixture.target
        )
        XCTAssertEqual(
            DeliveryVerifier.verifyDirectAXWrite(expectedText: "new", baseline: differentSelection, after: differentSelection),
            .unchanged
        )
    }

    func testVerifyDirectAXWriteIdenticalTextReplacementIsUnavailable() {
        let withRange = DeliveryObservationFixture.at("hello world", 6, 5, selectedText: "world")
        XCTAssertEqual(
            DeliveryVerifier.verifyDirectAXWrite(expectedText: "world", baseline: withRange, after: withRange),
            .unavailable
        )

        let withoutRangeExact = DeliveryVerifier.FocusedTextObservation(
            value: "hello world",
            selectedText: "world",
            selectedRange: nil,
            target: DeliveryObservationFixture.target
        )
        XCTAssertEqual(
            DeliveryVerifier.verifyDirectAXWrite(expectedText: "world", baseline: withoutRangeExact, after: withoutRangeExact),
            .unavailable
        )

        let withoutRangeNormalized = DeliveryVerifier.FocusedTextObservation(
            value: "hello\u{00A0}world",
            selectedText: "hello\u{00A0}world",
            selectedRange: nil,
            target: DeliveryObservationFixture.target
        )
        XCTAssertEqual(
            DeliveryVerifier.verifyDirectAXWrite(expectedText: "hello world", baseline: withoutRangeNormalized, after: withoutRangeNormalized),
            .unavailable
        )
    }

    func testVerifyDirectAXWriteUnreadableDifferentTargetInvalidRangeOrOtherChangeIsUnavailable() {
        let unreadable = DeliveryVerifier.FocusedTextObservation(
            value: nil,
            selectedText: nil,
            selectedRange: nil,
            target: DeliveryObservationFixture.target
        )
        XCTAssertEqual(
            DeliveryVerifier.verifyDirectAXWrite(expectedText: "world", baseline: unreadable, after: unreadable),
            .unavailable
        )

        let before = DeliveryObservationFixture.at("hello ", 6)
        let otherTarget = DeliveryObservationFixture.at("hello ", 6, target: AXUIElementCreateApplication(1))
        XCTAssertEqual(
            DeliveryVerifier.verifyDirectAXWrite(expectedText: "world", baseline: before, after: otherTarget),
            .unavailable
        )

        let invalidRange = DeliveryVerifier.FocusedTextObservation(
            value: "hello",
            selectedText: nil,
            selectedRange: NSRange(location: 50, length: 0),
            target: DeliveryObservationFixture.target
        )
        XCTAssertEqual(
            DeliveryVerifier.verifyDirectAXWrite(expectedText: "world", baseline: invalidRange, after: invalidRange),
            .unavailable
        )

        let partialChange = DeliveryObservationFixture.at("hello wor", 9)
        XCTAssertEqual(
            DeliveryVerifier.verifyDirectAXWrite(expectedText: "world", baseline: before, after: partialChange),
            .unavailable
        )
    }

    // MARK: - AXTextWriter.attemptAXDirectInjection

    func testDirectInjectionCondemnsReadableUnchangedDropWithSelectedRangeAndSkipsNextAttempt() {
        let store = AXWriteCapabilityStore()
        XCTAssertEqual(AXWriteCapabilityStore.seedVerdict(bundleID: unseededBundle), .unknown)

        let field = DirectField(value: "hello ", selectedRange: NSRange(location: 6, length: 0), role: "AXTextArea")
        field.lies = true
        let writer = field.makeWriter(capabilityStore: store)

        XCTAssertFalse(
            writer.attemptAXDirectInjection(text: "world", bundleID: unseededBundle, focus: .resolved(element))
        )
        XCTAssertEqual(field.writeCalls, 1)
        XCTAssertEqual(store.verdict(for: unseededBundle, role: "AXTextArea"), .falseSuccess)
        XCTAssertEqual(store.verdict(for: unseededBundle, role: "AXTextField"), .unknown)

        // Subsequent attempt for the same (bundleID, role) skips the AX write entirely.
        XCTAssertFalse(
            writer.attemptAXDirectInjection(text: "world", bundleID: unseededBundle, focus: .resolved(element))
        )
        XCTAssertEqual(field.writeCalls, 1)
    }

    func testDirectInjectionCondemnsReadableUnchangedDropWithoutSelectedRange() {
        let store = AXWriteCapabilityStore()
        let field = DirectField(value: "hello ", selectedRange: nil, selectedText: nil, role: "AXTextArea")
        field.lies = true
        let writer = field.makeWriter(capabilityStore: store)

        XCTAssertFalse(
            writer.attemptAXDirectInjection(text: "world", bundleID: unseededBundle, focus: .resolved(element))
        )
        XCTAssertEqual(field.writeCalls, 1)
        XCTAssertEqual(store.verdict(for: unseededBundle, role: "AXTextArea"), .falseSuccess)
    }

    func testDirectInjectionUnchangedDropWithNilBundleReturnsFalseWithoutRecording() {
        let store = AXWriteCapabilityStore()
        let field = DirectField(value: "hello ", selectedRange: NSRange(location: 6, length: 0), role: "AXTextArea")
        field.lies = true
        let writer = field.makeWriter(capabilityStore: store)

        XCTAssertFalse(
            writer.attemptAXDirectInjection(text: "world", bundleID: nil, focus: .resolved(element))
        )
        XCTAssertEqual(field.writeCalls, 1)
        XCTAssertEqual(store.verdict(for: unseededBundle, role: "AXTextArea"), .unknown)
    }

    func testDirectInjectionVerifiedDeliveryRecordsTrusted() {
        let store = AXWriteCapabilityStore()
        let field = DirectField(value: "hello ", selectedRange: NSRange(location: 6, length: 0), role: "AXTextField")
        let writer = field.makeWriter(capabilityStore: store)

        XCTAssertTrue(
            writer.attemptAXDirectInjection(text: "world", bundleID: unseededBundle, focus: .resolved(element))
        )
        XCTAssertEqual(field.value, "hello world")
        XCTAssertEqual(store.verdict(for: unseededBundle, role: "AXTextField"), .trusted)
    }

    func testDirectInjectionEmptyTextReturnsTrueWithoutRecordingTrusted() {
        let store = AXWriteCapabilityStore()
        let field = DirectField(value: "hello", selectedRange: NSRange(location: 5, length: 0), role: "AXTextField")
        let writer = field.makeWriter(capabilityStore: store)

        XCTAssertTrue(
            writer.attemptAXDirectInjection(text: "", bundleID: unseededBundle, focus: .resolved(element))
        )
        XCTAssertEqual(store.verdict(for: unseededBundle, role: "AXTextField"), .unknown)
    }

    func testDirectInjectionUnreadableFieldReturnsTrueWithoutRecordingVerdict() {
        let store = AXWriteCapabilityStore()
        let field = DirectField(value: nil, selectedRange: nil, selectedText: nil, role: "AXTextArea")
        let writer = field.makeWriter(capabilityStore: store)

        XCTAssertTrue(
            writer.attemptAXDirectInjection(text: "world", bundleID: unseededBundle, focus: .resolved(element))
        )
        XCTAssertEqual(field.writeCalls, 1)
        XCTAssertEqual(store.verdict(for: unseededBundle, role: "AXTextArea"), .unknown)
    }

    func testDirectInjectionIdenticalTextReplacementReturnsTrueWithoutCondemning() {
        let store = AXWriteCapabilityStore()
        let field = DirectField(
            value: "hello world",
            selectedRange: NSRange(location: 6, length: 5),
            selectedText: "world",
            role: "AXTextArea"
        )
        field.lies = true
        let writer = field.makeWriter(capabilityStore: store)

        XCTAssertTrue(
            writer.attemptAXDirectInjection(text: "world", bundleID: unseededBundle, focus: .resolved(element))
        )
        XCTAssertEqual(store.verdict(for: unseededBundle, role: "AXTextArea"), .unknown)
    }

    func testDirectInjectionAXErrorReturnsFalseWithoutCondemning() {
        let store = AXWriteCapabilityStore()
        let field = DirectField(value: "hello ", selectedRange: NSRange(location: 6, length: 0), role: "AXTextArea")
        field.writeError = .cannotComplete
        let writer = field.makeWriter(capabilityStore: store)

        XCTAssertFalse(
            writer.attemptAXDirectInjection(text: "world", bundleID: unseededBundle, focus: .resolved(element))
        )
        XCTAssertEqual(store.verdict(for: unseededBundle, role: "AXTextArea"), .unknown)
    }
}
