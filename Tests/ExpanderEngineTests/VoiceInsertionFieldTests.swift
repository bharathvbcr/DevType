import ApplicationServices
import XCTest
@testable import ExpanderEngine

final class VoiceInsertionFieldTests: XCTestCase {
    private let recorded = AXUIElementCreateApplication(101)
    private let other = AXUIElementCreateApplication(102)
    private let container = AXUIElementCreateApplication(103)

    private func access(
        focused: AXUIElement?,
        dead: AXUIElement? = nil,
        window: AXUIElement? = nil,
        foreign: AXUIElement? = nil,
        parents: [(child: AXUIElement, parent: AXUIElement)] = []
    ) -> VoiceInsertionField.Access {
        func same(_ element: AXUIElement, _ candidate: AXUIElement?) -> Bool {
            candidate.map { CFEqual($0, element) } ?? false
        }
        return VoiceInsertionField.Access(
            focused: { focused },
            role: { same($0, dead) ? nil : same($0, window) ? "AXWindow" : "AXTextArea" },
            processIdentifier: { same($0, foreign) ? 9 : 42 },
            ancestors: { element in parents.filter { CFEqual($0.child, element) }.map(\.parent) }
        )
    }

    func testAnotherLiveFieldInTheSameAppIsProof() {
        XCTAssertTrue(VoiceInsertionField.wasLeft(recorded, access: access(focused: other)))
    }

    func testTheSameFieldIsNotProof() {
        XCTAssertFalse(VoiceInsertionField.wasLeft(recorded, access: access(focused: recorded)))
    }

    /// Web and Electron hosts replace the element of a field that never changed. The old one
    /// stops answering, and refusing there would break the command for the whole app.
    func testARebuiltElementIsNotProof() {
        XCTAssertFalse(VoiceInsertionField.wasLeft(recorded, access: access(focused: other, dead: recorded)))
    }

    func testUnreadableFocusIsNotProof() {
        XCTAssertFalse(VoiceInsertionField.wasLeft(recorded, access: access(focused: nil)))
        XCTAssertFalse(VoiceInsertionField.wasLeft(recorded, access: access(focused: other, dead: other)))
        XCTAssertFalse(VoiceInsertionField.wasLeft(recorded, access: access(focused: other, window: other)))
        XCTAssertFalse(VoiceInsertionField.wasLeft(recorded, access: access(focused: other, foreign: other)))
    }

    func testAnElementInsideTheOtherIsNotProof() {
        XCTAssertFalse(VoiceInsertionField.wasLeft(
            recorded, access: access(focused: container, parents: [(recorded, container)])
        ))
        XCTAssertFalse(VoiceInsertionField.wasLeft(
            container, access: access(focused: recorded, parents: [(recorded, container)])
        ))
    }

    /// Such a host would otherwise refuse every "proofread final insertion".
    func testAHostThatNamesANewElementEachTimeIsNotRecorded() {
        var number: pid_t = 200
        var unstable = access(focused: nil)
        unstable.focused = {
            number += 1
            return AXUIElementCreateApplication(number)
        }
        XCTAssertNil(VoiceInsertionField.forInsertion(in: 42, access: unstable))
        XCTAssertEqual(
            VoiceInsertionField.forInsertion(in: 42, access: access(focused: recorded)), AXElementHandle(recorded)
        )
    }

    func testOnlyAReadableFieldOfTheTargetIsRecorded() {
        XCTAssertEqual(
            VoiceInsertionField.focused(in: 42, access: access(focused: recorded)), AXElementHandle(recorded)
        )
        XCTAssertNil(VoiceInsertionField.focused(in: 42, access: access(focused: recorded, window: recorded)))
        XCTAssertNil(VoiceInsertionField.focused(in: 7, access: access(focused: recorded)))
        XCTAssertNil(VoiceInsertionField.focused(in: 0, access: access(focused: recorded)))
        XCTAssertNil(VoiceInsertionField.focused(in: 42, access: access(focused: nil)))
    }
}
