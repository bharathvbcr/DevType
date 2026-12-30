@testable import DevTypeAppCore
import ApplicationServices
@testable import ExpanderEngine
import SourceTreeTestSupport
import XCTest

/// "Proofread final insertion" acts on what the previous dictation typed, or on nothing.
final class VoiceLastInsertionTests: XCTestCase {
    private typealias Record = VoiceInsertionService.LastInsertion

    func testRecordedInsertionBecomesAVerifiedReplacement() {
        let replacement = VoiceDictationController.lastInsertionReplacement(
            record: Record(text: "their going home", processIdentifier: 42),
            destinationPID: 42
        )
        XCTAssertEqual(replacement?.original, "their going home")
        // An unreadable field must refuse, or the result lands beside the original.
        XCTAssertEqual(replacement?.requiresEvidence, true)
        XCTAssertNil(replacement?.capturedElement)
    }

    func testRecordedFieldReachesTheReplacementCheck() throws {
        let field = AXElementHandle(AXUIElementCreateApplication(42))
        let replacement = VoiceDictationController.lastInsertionReplacement(
            record: Record(text: "their going home", processIdentifier: 42, field: field),
            destinationPID: 42
        )
        let captured = try XCTUnwrap(replacement?.capturedElement)
        XCTAssertEqual(AXElementHandle(captured), field)
    }

    /// Typing the result needs a live app, so the order of the check and the write is pinned here.
    func testTheFieldIsCheckedAgainRightBeforeTheResultIsTyped() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/VoiceDictationController.swift")
        let body = try SourceTree.functionBody("private func deliverAIText(", in: source)
        let check = try XCTUnwrap(body.range(of: "VoiceInsertionField.wasLeft(insertionField)"))
        let write = try XCTUnwrap(body.range(of: "TextInjectionPipeline.shared.inject("))
        XCTAssertLessThan(check.lowerBound, write.lowerBound)
    }

    /// With no usable record the controller shows `voice.ai.empty.lastInsertion`. It used to
    /// transform the spoken command instead.
    func testNoRecordForThisAppMeansNothingToActOn() {
        let record = Record(text: "their going home", processIdentifier: 42)
        XCTAssertNil(VoiceDictationController.lastInsertionReplacement(record: nil, destinationPID: 42))
        XCTAssertNil(VoiceDictationController.lastInsertionReplacement(record: record, destinationPID: 7))
        XCTAssertNil(VoiceDictationController.lastInsertionReplacement(record: record, destinationPID: nil))
        let unclaimed = Record(text: "their going home", processIdentifier: 0)
        XCTAssertNil(VoiceDictationController.lastInsertionReplacement(record: unclaimed, destinationPID: 0))
    }
}
