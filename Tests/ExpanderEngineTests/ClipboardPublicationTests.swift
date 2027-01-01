import AppKit
import SourceTreeTestSupport
import XCTest
@testable import ExpanderEngine

final class ClipboardPublicationTests: XCTestCase {
    func testEveryPublicationStepMustSucceed() {
        // Text plus three markers; image TIFF/PNG plus three markers.
        for stepCount in [4, 5] {
            for failure in 0..<stepCount {
                var count = 100
                var calls: [Int] = []
                let writes: [() -> Bool] = (0..<stepCount).map { index in {
                    calls.append(index)
                    return index != failure
                } }
                let result = PasteboardBroker.publishClipboard(
                    policy: .secret,
                    prepareForNewContents: { options in
                        XCTAssertEqual(options, .currentHostOnly)
                        count += 1
                        return count
                    },
                    currentChangeCount: { count }, writes: writes
                )
                XCTAssertEqual(result, .writeFailed(ownedChangeCount: 101))
                XCTAssertEqual(calls, Array(0...failure), "Nothing after a failed write may execute.")
            }
        }
    }

    func testExternalWriterAtEveryBoundaryIsNeverAdopted() {
        for stepCount in [4, 5] {
            for takeover in 0...stepCount {
                for writeSucceeds in [true, false] {
                    var count = 100
                    var calls = 0
                    let writes: [() -> Bool] = (0..<stepCount).map { index in {
                        calls += 1
                        if takeover == index + 1 { count += 1 }
                        return takeover == index + 1 ? writeSucceeds : true
                    } }
                    let result = PasteboardBroker.publishClipboard(
                        policy: .secret,
                        prepareForNewContents: { options in
                            XCTAssertEqual(options, .currentHostOnly)
                            count += 1
                            let owned = count
                            if takeover == 0 { count += 1 }
                            return owned
                        },
                        currentChangeCount: { count }, writes: writes
                    )
                    XCTAssertEqual(result, .ownershipLost)
                    XCTAssertEqual(calls, takeover)
                }
            }
        }
    }

    func testPreparedPublicationRetainsTheClearCount() {
        var count = 20
        let result = PasteboardBroker.publishClipboard(
            policy: .transientExpansion,
            prepareForNewContents: { options in
                XCTAssertEqual(options, .currentHostOnly)
                count += 1
                return count
            },
            currentChangeCount: { count }, writes: [{ true }, { true }]
        )
        XCTAssertEqual(result, .published(ownedChangeCount: 21))
    }

    func testEmptyOrOversizedPublicationDoesNotClearClipboard() {
        for count in [0, 17] {
            let result = PasteboardBroker.publishClipboard(
                policy: .clipboardRestore,
                prepareForNewContents: { _ in
                    XCTFail("Unprepared publication must leave the clipboard intact.")
                    return 0
                },
                currentChangeCount: { 0 }, writes: Array(repeating: { true }, count: count)
            )
            XCTAssertEqual(result, .notPrepared)
        }
    }

    func testOwnershipLostBeforeClearDoesNotClear() {
        let count = 5
        let result = PasteboardBroker.publishClipboard(
            policy: .clipboardRestore,
            prepareForNewContents: { _ in
                XCTFail("A mismatched expected count must not clear")
                return 0
            },
            currentChangeCount: { count },
            writes: [{ true }],
            expectedChangeCount: 4
        )
        XCTAssertEqual(result, .ownershipLost)
        XCTAssertEqual(count, 5)
    }

    func testRestoreDoesNotOverwriteExternalCopyWithStandardMarkers() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let broker = PasteboardBroker()
        let generation = broker.beginRestoreGeneration()
        let owned = board.clearContents()
        XCTAssertTrue(board.setString("generated", forType: .string))
        let ticket = PasteboardBroker.ClipboardTicket(
            pasteboard: board, oldItems: [[.string: Data("original".utf8)]],
            generation: generation, targetChangeCount: owned
        )
        // Clipboard managers and password managers use these same public markers.
        board.clearContents()
        XCTAssertTrue(board.setString("external copy", forType: .string))
        XCTAssertTrue(board.setData(Data(), forType: PasteboardBroker.concealedType))
        broker.restore(ticket)
        XCTAssertEqual(board.string(forType: .string), "external copy")
    }

    func testPublishPayloadAndRestoreScopeWritesToCurrentHostOnly() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        _ = board.prepareForNewContents(with: .currentHostOnly)
        XCTAssertTrue(board.setString("user-prior", forType: .string))

        var recordedOptions: [NSPasteboard.ContentsOptions] = []
        var env = PasteboardBroker.Environment.live
        env.pasteboard = { board }
        env.prepareForNewContents = { pasteboard, options in
            recordedOptions.append(options)
            return pasteboard.prepareForNewContents(with: options)
        }
        let broker = PasteboardBroker(hid: HIDKeyPoster.shared, environment: env)

        let ticket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("expanded".utf8))]
        ))
        XCTAssertEqual(recordedOptions, [.currentHostOnly])

        broker.restore(ticket)
        XCTAssertEqual(recordedOptions, [.currentHostOnly, .currentHostOnly])
        XCTAssertEqual(board.string(forType: .string), "user-prior")
        let restoredItem = try XCTUnwrap(board.pasteboardItems?.first)
        XCTAssertEqual(
            Array(restoredItem.types.prefix(2)),
            [PasteboardBroker.transientType, PasteboardBroker.autoGeneratedType]
        )
        XCTAssertNil(restoredItem.data(forType: PasteboardBroker.concealedType))

        // Empty-snapshot restore clears the board with .currentHostOnly as well.
        let emptyGeneration = broker.beginRestoreGeneration()
        let emptyTicket = PasteboardBroker.ClipboardTicket(
            pasteboard: board,
            oldItems: nil,
            generation: emptyGeneration,
            targetChangeCount: board.changeCount
        )
        broker.restore(emptyTicket)
        XCTAssertEqual(recordedOptions, [.currentHostOnly, .currentHostOnly, .currentHostOnly])
        XCTAssertTrue((board.types ?? []).isEmpty)
    }

    func testCopyCaptureRestoreScopesClearsToCurrentHostOnlyAndMarksRestoredItems() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        _ = board.prepareForNewContents(with: .currentHostOnly)
        XCTAssertTrue(board.setString("prior-user-clip", forType: .string))

        var recordedOptions: [NSPasteboard.ContentsOptions] = []
        var env = PasteboardBroker.Environment.live
        env.pasteboard = { board }
        env.prepareForNewContents = { pasteboard, options in
            recordedOptions.append(options)
            return pasteboard.prepareForNewContents(with: options)
        }
        let broker = PasteboardBroker(hid: HIDKeyPoster.shared, environment: env)

        let outcome = broker.captureSelectionViaCopy(
            pasteboard: board,
            expectedFrontmostPID: 4_242,
            timeout: 0.2,
            pollInterval: 0.005,
            frontmostPIDProvider: { 4_242 },
            secureInputProvider: { false },
            postCopy: {
                _ = board.prepareForNewContents(with: .currentHostOnly)
                return board.setString("captured-selection", forType: .string)
            }
        )

        XCTAssertEqual(outcome, .captured("captured-selection", markers: []))
        XCTAssertEqual(recordedOptions, [.currentHostOnly])
        XCTAssertEqual(board.string(forType: .string), "prior-user-clip")
        let restoredItem = try XCTUnwrap(board.pasteboardItems?.first)
        XCTAssertEqual(
            Array(restoredItem.types.prefix(2)),
            [PasteboardBroker.transientType, PasteboardBroker.autoGeneratedType]
        )
        XCTAssertNil(restoredItem.data(forType: PasteboardBroker.concealedType))
    }

    func testMakeRestoredItemsPrependsTransientAndAutoGeneratedWithoutConcealed() throws {
        let snapshot: PasteboardBroker.PasteboardSnapshot = [[
            .string: Data("hello".utf8),
            .html: Data("<b>hello</b>".utf8)
        ]]

        let items = try XCTUnwrap(PasteboardBroker.makeRestoredItems(snapshot))
        XCTAssertEqual(items.count, 1)
        let types = items[0].types
        XCTAssertEqual(
            Array(types.prefix(2)),
            [PasteboardBroker.transientType, PasteboardBroker.autoGeneratedType],
            "Privacy markers must precede restored user flavors: \(types.map(\.rawValue))"
        )
        let stringIndex = try XCTUnwrap(types.firstIndex(of: .string))
        let htmlIndex = try XCTUnwrap(types.firstIndex(of: .html))
        XCTAssertGreaterThan(stringIndex, 1)
        XCTAssertGreaterThan(htmlIndex, 1)
        XCTAssertFalse(types.contains(PasteboardBroker.concealedType))
        XCTAssertEqual(items[0].string(forType: .string), "hello")
        XCTAssertEqual(items[0].data(forType: .html), Data("<b>hello</b>".utf8))

        // Concealed marker is preserved only when the original snapshot already contained it.
        let concealedSnapshot: PasteboardBroker.PasteboardSnapshot = [[
            .string: Data("already-concealed".utf8),
            PasteboardBroker.concealedType: Data()
        ]]
        let concealedItems = try XCTUnwrap(PasteboardBroker.makeRestoredItems(concealedSnapshot))
        XCTAssertTrue(concealedItems[0].types.contains(PasteboardBroker.concealedType))
        XCTAssertEqual(
            Array(concealedItems[0].types.prefix(2)),
            [PasteboardBroker.transientType, PasteboardBroker.autoGeneratedType]
        )
    }

    func testSecretClipboardAndPasteboardBrokerContainNoUnprotectedClearContentsCalls() throws {
        for path in [
            "Sources/ExpanderEngine/Engine/SecretClipboard.swift",
            "Sources/ExpanderEngine/Engine/PasteboardBroker.swift"
        ] {
            let source = try SourceTree.text(path)
            XCTAssertFalse(
                source.contains(".clearContents()"),
                "\(path) must use prepareForNewContents(with: .currentHostOnly) instead of raw clearContents()."
            )
        }
    }

    func testPublishPayloadOwnershipLostRetryReReadsLivePasteboard() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        _ = board.prepareForNewContents(with: .currentHostOnly)
        XCTAssertTrue(board.setString("initial-user-clipboard", forType: .string))

        var snapshotCalls = 0
        var env = PasteboardBroker.Environment.live
        env.pasteboard = { board }
        env.snapshot = { pasteboard in
            snapshotCalls += 1
            let captured = PasteboardBroker.snapshotPasteboard(pasteboard)
            if snapshotCalls == 1 {
                // External copy lands between snapshot and prepareForNewContents, triggering .ownershipLost.
                _ = pasteboard.prepareForNewContents(with: .currentHostOnly)
                _ = pasteboard.setString("concurrent-user-copy", forType: .string)
            }
            return captured
        }
        let broker = PasteboardBroker(hid: HIDKeyPoster.shared, environment: env)

        let ticket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("expanded".utf8))]
        ))
        XCTAssertEqual(snapshotCalls, 2, "publishPayload must re-read the live pasteboard on .ownershipLost retry")
        XCTAssertEqual(board.string(forType: .string), "expanded")

        broker.restore(ticket)
        XCTAssertEqual(
            board.string(forType: .string),
            "concurrent-user-copy",
            "restore must put back the concurrent copy re-read on retry rather than the stale initial snapshot"
        )
    }

    func testRestoreWriteFailedRetryKeepsPendingTicketSynchronizedForReadersAndTermination() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        _ = board.prepareForNewContents(with: .currentHostOnly)
        XCTAssertTrue(board.setString("user-prior", forType: .string))

        var failNextWrite = false
        var env = PasteboardBroker.Environment.live
        env.pasteboard = { board }
        env.writeObjects = { pasteboard, objects in
            if failNextWrite {
                failNextWrite = false
                return false
            }
            return pasteboard.writeObjects(objects)
        }
        let broker = PasteboardBroker(hid: HIDKeyPoster.shared, environment: env)

        let ticket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("expanded".utf8))]
        ))
        let publishedChangeCount = ticket.targetChangeCount

        // Trigger .writeFailed after prepareForNewContents clears the pasteboard.
        failNextWrite = true
        broker.restore(ticket)

        let clearedOwnedChangeCount = board.changeCount
        XCTAssertNotEqual(clearedOwnedChangeCount, publishedChangeCount)
        XCTAssertTrue(broker.holdsPublishedPayload())
        XCTAssertEqual(
            broker.currentUserClipboardState(),
            PasteboardBroker.UserClipboardReadState(
                changeCount: clearedOwnedChangeCount,
                holdsPublishedPayload: true
            )
        )
        XCTAssertEqual(broker.userClipboardPrivacyMarkers(), [])
        XCTAssertEqual(broker.readUserClipboardString(), "user-prior")

        // App termination during the retry delay must still recognize ownership and restore immediately.
        broker.restorePendingClipboardForTermination()
        XCTAssertEqual(board.string(forType: .string), "user-prior")
        XCTAssertFalse(broker.currentUserClipboardState().holdsPublishedPayload)
    }

    func testOverlappingPublishDuringRestoreWriteFailedRetryInheritsUserSnapshot() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        _ = board.prepareForNewContents(with: .currentHostOnly)
        XCTAssertTrue(board.setString("user-prior", forType: .string))

        var failNextWrite = false
        var env = PasteboardBroker.Environment.live
        env.pasteboard = { board }
        env.writeObjects = { pasteboard, objects in
            if failNextWrite {
                failNextWrite = false
                return false
            }
            return pasteboard.writeObjects(objects)
        }
        let broker = PasteboardBroker(hid: HIDKeyPoster.shared, environment: env)

        let firstTicket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("first-expansion".utf8))]
        ))

        // First restore attempt clears the board and fails writeObjects, scheduling a delayed retry.
        failNextWrite = true
        broker.restore(firstTicket)
        XCTAssertEqual(
            broker.publicationGateRemaining(),
            0,
            "clearing pendingLeaseDeadline on .writeFailed retry must prevent overlapping expansions from stalling"
        )

        // An overlapping expansion during the retry window must inherit user-prior instead of snapshotting the cleared board.
        let secondTicket = try XCTUnwrap(broker.publishPayload(
            on: board,
            representations: [(.string, Data("second-expansion".utf8))]
        ))
        XCTAssertEqual(board.string(forType: .string), "second-expansion")

        // Pump past the delayed retry to verify the superseded first restore does not clobber the second expansion.
        let retrySettledAt = InputClock.monotonicNow() + InjectTiming.pasteboardRestoreRetryDelay + 0.05
        while InputClock.monotonicNow() < retrySettledAt {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertEqual(board.string(forType: .string), "second-expansion")

        broker.restore(secondTicket)
        XCTAssertEqual(
            board.string(forType: .string),
            "user-prior",
            "overlapping expansion must inherit the original user clipboard across the .writeFailed retry window"
        )
    }
}
