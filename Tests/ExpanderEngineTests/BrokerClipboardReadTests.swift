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

    func testRestoreRoundTripPreservesThirdPartySuppressorsWhileAllowingDevTypeReads() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let broker = makeBroker(board: board)

        board.clearContents()
        board.setString("normal-user-clipboard", forType: .string)

        let ticket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("EXPANDED-SNIPPET".utf8))]
        ))
        broker.registerPendingTicket(ticket)
        broker.restore(ticket)

        XCTAssertFalse(broker.holdsPublishedPayload())
        let restoredItemTypes = try XCTUnwrap(board.pasteboardItems?.first?.types)
        XCTAssertEqual(
            Array(restoredItemTypes.prefix(2)),
            [PasteboardBroker.transientType, PasteboardBroker.autoGeneratedType],
            "Restored board must still carry TransientType and AutoGeneratedType for third-party clipboard managers"
        )
        XCTAssertFalse(restoredItemTypes.contains(PasteboardBroker.concealedType))
        XCTAssertEqual(
            broker.userClipboardPrivacyMarkers(),
            [],
            "DevType's own restore markers must not be reported as user-originated privacy markers"
        )
        XCTAssertEqual(
            broker.readUserClipboardString(rejectTransient: true),
            "normal-user-clipboard",
            "DevType readers with rejectTransient must still read normal restored user text"
        )
    }

    func testRestoreRoundTripPreservesOriginalExternalTransientMarker() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let broker = makeBroker(board: board)

        writeMarkedString("external-transient-text", markers: [PasteboardBroker.transientType], to: board)

        let ticket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("EXPANDED-SNIPPET".utf8))]
        ))
        broker.registerPendingTicket(ticket)
        broker.restore(ticket)

        XCTAssertTrue(
            broker.userClipboardPrivacyMarkers().isTransient,
            "Originally transient clipboards must remain marked transient after restoration"
        )
        XCTAssertNil(
            broker.readUserClipboardString(rejectTransient: true),
            "Originally transient clipboards must remain rejected when rejectTransient is true"
        )
        XCTAssertEqual(
            broker.readUserClipboardString(rejectTransient: false),
            "external-transient-text"
        )
    }

    func testExternalTransientOrConcealedWriteInvalidatesRestoreRecordImmediately() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let broker = makeBroker(board: board)

        board.clearContents()
        board.setString("normal-user-clipboard", forType: .string)

        let ticket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("EXPANDED-SNIPPET".utf8))]
        ))
        broker.registerPendingTicket(ticket)
        broker.restore(ticket)
        XCTAssertEqual(broker.readUserClipboardString(rejectTransient: true), "normal-user-clipboard")

        writeMarkedString("external-temp", markers: [PasteboardBroker.transientType], to: board)
        XCTAssertTrue(broker.userClipboardPrivacyMarkers().isTransient)
        XCTAssertNil(broker.readUserClipboardString(rejectTransient: true))

        writeMarkedString("external-secret", markers: [PasteboardBroker.concealedType], to: board)
        XCTAssertTrue(broker.userClipboardPrivacyMarkers().isConcealed)
        XCTAssertNil(broker.readUserClipboardString(rejectTransient: false))
        XCTAssertNil(broker.readUserClipboardString(rejectTransient: true))
    }

    func testChainedExpansionsStripSyntheticRestoreMarkersWithoutDroppingOriginalTransient() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let broker = makeBroker(board: board)

        // 1. Normal user clipboard across two back-to-back expansions.
        board.clearContents()
        board.setString("chained-normal-text", forType: .string)

        let firstTicket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("FIRST-EXPANSION".utf8))]
        ))
        broker.registerPendingTicket(firstTicket)
        broker.restore(firstTicket)

        let secondTicket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("SECOND-EXPANSION".utf8))]
        ))
        broker.registerPendingTicket(secondTicket)

        let secondOldTypes = secondTicket.oldItems?.flatMap(\.keys) ?? []
        XCTAssertFalse(
            secondOldTypes.contains(PasteboardBroker.transientType),
            "Chained expansion must strip synthetic TransientType before storing pendingTicket.oldItems"
        )
        XCTAssertFalse(
            secondOldTypes.contains(PasteboardBroker.autoGeneratedType),
            "Chained expansion must strip synthetic AutoGeneratedType before storing pendingTicket.oldItems"
        )
        XCTAssertEqual(broker.userClipboardPrivacyMarkers(), [])
        XCTAssertEqual(broker.readUserClipboardString(rejectTransient: true), "chained-normal-text")

        broker.restore(secondTicket)
        XCTAssertEqual(broker.userClipboardPrivacyMarkers(), [])
        XCTAssertEqual(broker.readUserClipboardString(rejectTransient: true), "chained-normal-text")

        // 2. Externally transient clipboard across two back-to-back expansions must stay transient.
        writeMarkedString("chained-transient-text", markers: [PasteboardBroker.transientType], to: board)

        let transientFirst = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("FIRST-EXPANSION".utf8))]
        ))
        broker.registerPendingTicket(transientFirst)
        broker.restore(transientFirst)

        let transientSecond = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("SECOND-EXPANSION".utf8))]
        ))
        broker.registerPendingTicket(transientSecond)
        XCTAssertTrue(broker.userClipboardPrivacyMarkers().isTransient)
        XCTAssertNil(broker.readUserClipboardString(rejectTransient: true))

        broker.restore(transientSecond)
        XCTAssertTrue(broker.userClipboardPrivacyMarkers().isTransient)
        XCTAssertNil(broker.readUserClipboardString(rejectTransient: true))
    }

    func testCopyFallbackCaptureRestoreRemainsReadableWithRejectTransient() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let broker = makeBroker(board: board)

        board.clearContents()
        board.setString("before-copy-capture", forType: .string)

        let outcome = broker.captureSelectionViaCopy(
            pasteboard: board,
            expectedFrontmostPID: 42,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 42 },
            secureInputProvider: { false },
            postCopy: {
                board.clearContents()
                board.setString("captured-selection", forType: .string)
                return true
            }
        )

        XCTAssertEqual(outcome, .captured("captured-selection", markers: []))
        let restoredTypes = try XCTUnwrap(board.pasteboardItems?.first?.types)
        XCTAssertEqual(
            Array(restoredTypes.prefix(2)),
            [PasteboardBroker.transientType, PasteboardBroker.autoGeneratedType]
        )
        XCTAssertEqual(broker.userClipboardPrivacyMarkers(), [])
        XCTAssertEqual(broker.readUserClipboardString(rejectTransient: true), "before-copy-capture")
    }

    func testSecretClipboardExpiryRestoreRemainsReadableWithRejectTransient() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let broker = makeBroker(board: board)
        let secretClipboard = SecretClipboard()

        board.clearContents()
        board.setString("before-secret-copy", forType: .string)

        // Park the user's clipboard behind an active expansion ticket, then copy a secret.
        let ticket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("IN-FLIGHT-EXPANSION".utf8))]
        ))
        broker.registerPendingTicket(ticket)

        let copyOutcome = secretClipboard.copyResult(
            "top-secret-password",
            pasteboard: board,
            broker: broker,
            schedule: { _, _ in }
        )
        XCTAssertTrue(copyOutcome.didCopy)
        XCTAssertNil(broker.readUserClipboardString(rejectTransient: true))

        let clearOutcome = secretClipboard.clearIfStillOurs(pasteboard: board)
        XCTAssertEqual(clearOutcome, .cleared)
        let restoredTypes = try XCTUnwrap(board.pasteboardItems?.first?.types)
        XCTAssertEqual(
            Array(restoredTypes.prefix(2)),
            [PasteboardBroker.transientType, PasteboardBroker.autoGeneratedType]
        )
        XCTAssertEqual(broker.userClipboardPrivacyMarkers(), [])
        XCTAssertEqual(broker.readUserClipboardString(rejectTransient: true), "before-secret-copy")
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
