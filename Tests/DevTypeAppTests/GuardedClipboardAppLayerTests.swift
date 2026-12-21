import AppKit
import ExpanderEngine
import SourceTreeTestSupport
import XCTest
@testable import DevTypeAppCore

final class GuardedClipboardAppLayerTests: XCTestCase {
    func testGuardedClipboardReaderRejectsConcealedAcrossAppLayerSurfaces() {
        let board = NSPasteboard(name: NSPasteboard.Name("dev.devtype.test.app-guarded.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }

        // Concealed password payload (e.g. from a password manager).
        let secretItem = NSPasteboardItem()
        secretItem.setData(Data(), forType: PasteboardBroker.concealedType)
        secretItem.setString("hunter2-secret-password", forType: .string)
        board.clearContents()
        XCTAssertTrue(board.writeObjects([secretItem]))

        XCTAssertNil(
            GuardedClipboardReader.readString(from: board),
            "Concealed clipboard payloads must never be returned to inline search, palette ops, or snippet copy"
        )

        // Plain user text payload is still readable.
        board.clearContents()
        XCTAssertTrue(board.setString("hello devtype", forType: .string))
        XCTAssertEqual(GuardedClipboardReader.readString(from: board), "hello devtype")
    }

    func testAppLayerClipboardSurfacesRouteThroughGuardedClipboardReader() throws {
        let guardedFiles = [
            "Sources/DevTypeAppCore/AppDelegate+Delivery.swift",
            "Sources/DevTypeAppCore/AppDelegate+Secrets.swift",
            "Sources/DevTypeAppCore/AppDelegate+Palette.swift",
            "Sources/DevTypeAppCore/InlineSearchPanel.swift"
        ]

        for path in guardedFiles {
            let source = try SourceTree.text(path)
            XCTAssertTrue(
                source.contains("GuardedClipboardReader.readString("),
                "\(path) must route clipboard reads through GuardedClipboardReader.readString"
            )
            XCTAssertFalse(
                source.contains("NSPasteboard.general.string(forType: .string)"),
                "\(path) must not bypass GuardedClipboardReader with direct NSPasteboard.general.string reads"
            )
        }
    }
}
