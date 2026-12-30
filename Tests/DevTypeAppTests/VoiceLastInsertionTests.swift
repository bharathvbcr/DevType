@testable import DevTypeAppCore
@testable import ExpanderEngine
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
