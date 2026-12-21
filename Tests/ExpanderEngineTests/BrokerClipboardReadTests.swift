import AppKit
import CoreGraphics
import SourceTreeTestSupport
import XCTest
@testable import ExpanderEngine

final class BrokerClipboardReadTests: XCTestCase {
    private struct NoLayout: KeyboardLayoutProviding {
        func currentSourceID() -> String? { nil }
        func keyCode(for character: Character) -> CGKeyCode? { nil }
    }

    private func makeBroker(board: NSPasteboard) -> PasteboardBroker {
        let hid = HIDKeyPoster(
            commandEventIO: .init(canPost: { true }, post: { _ in }, pause: {}),
            layout: KeyboardLayoutState(provider: NoLayout())
        )
        var environment = PasteboardBroker.Environment()
        environment.pasteboard = { board }
        environment.canPostEvents = { true }
        environment.secureInputActive = { false }
        environment.targetCurrent = { _, _, _ in true }
        return PasteboardBroker(
            hid: hid,
            verifier: DeliveryVerifier.shared,
            timing: InjectTimingStore(),
            environment: environment
        )
    }

    private func writeMarkedString(
        _ text: String,
        markers: [NSPasteboard.PasteboardType],
        to board: NSPasteboard
    ) {
        board.clearContents()
        let item = NSPasteboardItem()
        for marker in markers {
            item.setData(Data(), forType: marker)
        }
        item.setData(Data(text.utf8), forType: .string)
        board.writeObjects([item])
    }

    func testReadUserClipboardStringReturnsPendingOldItemsWhenBrokerOwnsBoard() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let broker = makeBroker(board: board)

        board.clearContents()
        board.setString("https://example.com/original", forType: .string)

        let ticket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("IN-FLIGHT-EXPANSION".utf8))]
        ))
        broker.registerPendingTicket(ticket)

        XCTAssertEqual(board.string(forType: .string), "IN-FLIGHT-EXPANSION")
        XCTAssertTrue(broker.holdsPublishedPayload())
        XCTAssertEqual(
            broker.readUserClipboardString(),
            "https://example.com/original",
            "Active broker lease must return the user's saved clipboard from pendingTicket.oldItems, not the in-flight expansion payload"
        )
    }

    func testReadUserClipboardStringReturnsNilWhenBoardIsConcealed() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let broker = makeBroker(board: board)

        writeMarkedString("s3cr3t-p@ssword", markers: [PasteboardBroker.concealedType], to: board)

        XCTAssertNil(
            broker.readUserClipboardString(),
            "Payloads marked org.nspasteboard.ConcealedType must be refused"
        )
        XCTAssertNil(
            broker.readUserClipboardString(rejectTransient: true),
            "Concealed payloads must also be refused when rejectTransient is true"
        )
    }

    func testReadUserClipboardStringRejectsTransientOnlyWhenRequested() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let broker = makeBroker(board: board)

        writeMarkedString("temporary-copy", markers: [PasteboardBroker.transientType], to: board)

        XCTAssertEqual(broker.readUserClipboardString(rejectTransient: false), "temporary-copy")
        XCTAssertNil(broker.readUserClipboardString(rejectTransient: true))
    }

    func testReadUserClipboardStringReadsLiveBoardWhenUserCopiesDuringActiveLease() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let broker = makeBroker(board: board)

        board.clearContents()
        board.setString("before-expansion", forType: .string)

        let ticket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("IN-FLIGHT-EXPANSION".utf8))]
        ))
        broker.registerPendingTicket(ticket)

        // User manually copies new text before the restore timer fires.
        board.clearContents()
        board.setString("fresh-user-copy", forType: .string)

        XCTAssertNotEqual(board.changeCount, ticket.targetChangeCount)
        XCTAssertFalse(broker.holdsPublishedPayload())
        XCTAssertEqual(
            broker.readUserClipboardString(),
            "fresh-user-copy",
            "Advancing changeCount past pendingTicket.targetChangeCount must ignore the stale ticket and read the new live clipboard"
        )
    }

    func testReadUserClipboardStringReturnsNilWhenUserCopiesConcealedDuringActiveLease() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let broker = makeBroker(board: board)

        board.clearContents()
        board.setString("before-expansion", forType: .string)

        let ticket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("IN-FLIGHT-EXPANSION".utf8))]
        ))
        broker.registerPendingTicket(ticket)

        writeMarkedString("new-password", markers: [PasteboardBroker.concealedType], to: board)

        XCTAssertNil(
            broker.readUserClipboardString(),
            "A concealed secret copied during an active lease must be refused"
        )
    }

    func testReadUserClipboardStringReturnsNilWhenPendingOldItemsIsNil() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let broker = makeBroker(board: board)

        // Concealed payload before expansion means acquireUserClipboardSnapshot refuses to adopt it (oldItems == nil).
        writeMarkedString("prior-secret", markers: [PasteboardBroker.concealedType], to: board)

        let ticket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("IN-FLIGHT-EXPANSION".utf8))]
        ))
        broker.registerPendingTicket(ticket)

        XCTAssertNil(ticket.oldItems)
        XCTAssertNil(
            broker.readUserClipboardString(),
            "When pendingTicket.oldItems is nil, readUserClipboardString must return nil rather than leaking the in-flight payload"
        )
    }

    func testUserClipboardPrivacyMarkersReflectPendingSnapshotDuringActiveLease() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let broker = makeBroker(board: board)

        board.clearContents()
        board.setString("plain-user-text", forType: .string)

        let ticket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("IN-FLIGHT-EXPANSION".utf8))]
        ))
        broker.registerPendingTicket(ticket)

        XCTAssertEqual(
            broker.userClipboardPrivacyMarkers(),
            [],
            "During an active lease, privacy markers must reflect the user's saved clipboard, not DevType's own concealed/transient paste payload"
        )
    }

    func testDynamicTemplateEngineMacroRendererAndExpansionEnvironmentUseBrokerAndRejectConcealed() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let broker = makeBroker(board: board)
        let macroEnv = MacroEnvironment(clipboardProvider: {
            GuardedClipboardReader.readString(from: broker)
        })
        let expansionEnv = EventTapEngine.ExpansionEnvironment.live(pasteboardBroker: broker)

        // 1. Active broker lease: all readers resolve the user's saved clipboard, not the in-flight payload.
        board.clearContents()
        board.setString("https://devtype.example/docs", forType: .string)
        let ticket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("FIRST-SNIPPET-BODY".utf8))]
        ))
        broker.registerPendingTicket(ticket)

        XCTAssertEqual(GuardedClipboardReader.readString(from: broker), "https://devtype.example/docs")
        XCTAssertEqual(
            DynamicTemplateEngine.shared.resolve("Link: {{clipboard}}", environment: macroEnv).text,
            "Link: https://devtype.example/docs"
        )
        XCTAssertEqual(
            MacroRenderer.expand(content: "Link: %clipboard", environment: macroEnv).text,
            "Link: https://devtype.example/docs"
        )
        XCTAssertEqual(expansionEnv.clipboardString(), "https://devtype.example/docs")

        // 2. Concealed payload: all readers refuse it and never leak secret bytes.
        writeMarkedString("top-secret-token", markers: [PasteboardBroker.concealedType], to: board)

        XCTAssertNil(GuardedClipboardReader.readString(from: broker))
        XCTAssertEqual(
            DynamicTemplateEngine.shared.resolve("Link: {{clipboard}}", environment: macroEnv).text,
            "Link: "
        )
        XCTAssertEqual(
            MacroRenderer.expand(content: "Link: %clipboard", environment: macroEnv).text,
            "Link: "
        )
        XCTAssertNil(expansionEnv.clipboardString())
    }

    func testNoUnguardedGeneralPasteboardStringReadsRemain() throws {
        let directories = [
            SourceTree.root.appendingPathComponent("Sources/ExpanderEngine"),
            SourceTree.root.appendingPathComponent("Sources/DevTypeAppCore")
        ]
        var violations: [String] = []
        for directory in directories {
            guard let enumerator = FileManager.default.enumerator(
                at: directory,
                includingPropertiesForKeys: nil
            ) else {
                XCTFail("Could not enumerate \(directory.path)")
                continue
            }
            for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
                let contents = try String(contentsOf: fileURL, encoding: .utf8)
                for (index, line) in contents.components(separatedBy: .newlines).enumerated()
                    where line.contains("NSPasteboard.general.string(forType:") {
                    let relative = fileURL.path.replacingOccurrences(of: SourceTree.root.path + "/", with: "")
                    violations.append("\(relative):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
        }
        XCTAssertTrue(
            violations.isEmpty,
            "All clipboard string reads in ExpanderEngine and DevTypeAppCore must go through PasteboardBroker.readUserClipboardString:\n\(violations.joined(separator: "\n"))"
        )
    }
}
