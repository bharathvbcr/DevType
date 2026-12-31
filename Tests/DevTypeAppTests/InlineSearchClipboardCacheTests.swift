import AppKit
import CoreGraphics
import XCTest
@testable import DevTypeAppCore
@testable import ExpanderEngine

@MainActor
final class InlineSearchClipboardCacheTests: XCTestCase {
    private struct NoLayout: KeyboardLayoutProviding {
        func currentSourceID() -> String? { nil }
        func keyCode(for character: Character) -> CGKeyCode? { nil }
    }

    private var tempDirectories: [URL] = []

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    override func tearDown() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories.removeAll()
        super.tearDown()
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

    private func makeController(broker: PasteboardBroker) throws -> InlineSearchController {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeInlineSearchClipboardTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectories.append(directory)
        let file = directory.appendingPathComponent("library.json")
        try JSONEncoder().encode(SnippetDocument(groups: [SnippetGroup(name: "General")])).write(to: file)
        let store = SnippetStore(fileURL: file)
        return InlineSearchController(
            store: store,
            loc: LocalizationManager.shared,
            pasteboardBroker: broker,
            onPick: { _ in },
            onCancel: {}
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

    func testRefreshClipboardCacheRejectsConcealedAndTransientPayloads() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let broker = makeBroker(board: board)
        let controller = try makeController(broker: broker)

        board.clearContents()
        board.setString("https://example.com/public", forType: .string)
        controller.refreshClipboardCache()
        XCTAssertEqual(controller.cachedClipboardPreview, "https://example.com/public")

        writeMarkedString("super-secret-password", markers: [PasteboardBroker.concealedType], to: board)
        controller.refreshClipboardCache()
        XCTAssertNil(
            controller.cachedClipboardPreview,
            "Concealed payloads must never populate the inline search clipboard cache"
        )

        writeMarkedString("transient-preview", markers: [PasteboardBroker.transientType], to: board)
        controller.refreshClipboardCache()
        XCTAssertNil(
            controller.cachedClipboardPreview,
            "Transient payloads must never populate the inline search clipboard cache"
        )
    }

    func testRefreshClipboardCacheReadsPendingOldItemsDuringActiveLeaseWithoutSubstitutingInFlightPayload() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let broker = makeBroker(board: board)
        let controller = try makeController(broker: broker)

        board.clearContents()
        board.setString("user-original-clipboard", forType: .string)

        let ticket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("IN-FLIGHT-EXPANSION".utf8))]
        ))
        broker.registerPendingTicket(ticket)

        controller.refreshClipboardCache()
        XCTAssertEqual(
            controller.cachedClipboardPreview,
            "user-original-clipboard",
            "Inline search clipboard cache must read pendingTicket.oldItems during an active lease rather than caching DevType's own expansion payload"
        )

        // When broker ownership ends without changing the board's changeCount (e.g. invalidated),
        // the cache must re-evaluate because broker ownership state flipped.
        broker.invalidatePendingRestore()
        controller.refreshClipboardCache()
        XCTAssertNil(
            controller.cachedClipboardPreview,
            "Once broker ownership ends, the board's concealed/transient markers must be enforced on refresh"
        )
    }

    func testRefreshClipboardCachePopulatesPreviewAfterSingleAndChainedRestores() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let broker = makeBroker(board: board)
        let controller = try makeController(broker: broker)

        board.clearContents()
        board.setString("https://devtype.example/restored", forType: .string)

        // First expansion publish → restore.
        let firstTicket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("FIRST-EXPANSION".utf8))]
        ))
        broker.registerPendingTicket(firstTicket)
        broker.restore(firstTicket)

        controller.refreshClipboardCache()
        XCTAssertEqual(
            controller.cachedClipboardPreview,
            "https://devtype.example/restored",
            "Inline search must keep showing restored normal user text after expansion restore"
        )

        // Second chained expansion publish → active lease → restore.
        let secondTicket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("SECOND-EXPANSION".utf8))]
        ))
        broker.registerPendingTicket(secondTicket)
        controller.refreshClipboardCache()
        XCTAssertEqual(
            controller.cachedClipboardPreview,
            "https://devtype.example/restored",
            "Chained expansion must preserve non-transient preview during the second lease"
        )

        broker.restore(secondTicket)
        controller.refreshClipboardCache()
        XCTAssertEqual(
            controller.cachedClipboardPreview,
            "https://devtype.example/restored",
            "Chained expansion must preserve non-transient preview after the second restore"
        )

        // An external transient copy after restore must immediately blank the preview.
        writeMarkedString("external-transient", markers: [PasteboardBroker.transientType], to: board)
        controller.refreshClipboardCache()
        XCTAssertNil(controller.cachedClipboardPreview)

        // Restoring an externally transient clipboard must still keep the preview blank.
        let transientTicket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("THIRD-EXPANSION".utf8))]
        ))
        broker.registerPendingTicket(transientTicket)
        broker.restore(transientTicket)
        controller.refreshClipboardCache()
        XCTAssertNil(
            controller.cachedClipboardPreview,
            "Restored externally transient clipboard must remain hidden from inline search preview"
        )
    }
}
