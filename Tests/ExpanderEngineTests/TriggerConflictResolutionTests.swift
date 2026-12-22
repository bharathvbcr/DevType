import Foundation
import XCTest
@testable import ExpanderEngine

final class TriggerConflictResolutionTests: XCTestCase {
    private func snippet(
        _ trigger: String,
        id: UUID = UUID(),
        title: String = "Snippet",
        enabled: Bool = true,
        caseSensitive: Bool = false
    ) -> SnippetModel {
        SnippetModel(
            id: id,
            title: title,
            triggerKeyword: trigger,
            replacementText: title,
            isCaseSensitive: caseSensitive,
            enabled: enabled
        )
    }

    private func temporaryStore() -> (SnippetStore, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevType-ConflictResolution-\(UUID().uuidString)")
        return (SnippetStore(fileURL: directory.appendingPathComponent("snippets.json")), directory)
    }

    func testDisabledSnippetsCannotCreateAnyKindOfMatcherConflict() {
        let disabledEmpty = snippet("", title: "Empty", enabled: false)
        let enabledDuplicate = snippet(":dup", title: "Live")
        let disabledDuplicate = snippet(":dup", title: "Off", enabled: false)
        let enabledSensitive = snippet(":Case", title: "Sensitive", caseSensitive: true)
        let disabledInsensitive = snippet(":case", title: "Insensitive", enabled: false)

        let conflicts = SnippetStore.triggerConflicts(in: [SnippetGroup(name: "G", snippets: [
            disabledEmpty, enabledDuplicate, disabledDuplicate, enabledSensitive, disabledInsensitive,
        ])])

        XCTAssertTrue(conflicts.isEmpty, "Disabled snippets never reach AbbreviationMatcher and cannot conflict.")
    }

    func testDisabledGroupsCannotCreateMatcherConflicts() {
        let groups = [
            SnippetGroup(name: "Live", snippets: [snippet(":same", title: "Live")]),
            SnippetGroup(name: "Off", enabled: false, snippets: [snippet(":same", title: "Off")]),
        ]

        XCTAssertTrue(SnippetStore.triggerConflicts(in: groups).isEmpty)
    }

    func testDisableResolutionPersistsAgainstLatestLibraryAndPreservesConcurrentEdits() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = snippet(":same", title: "Target")
        let peer = snippet(":same", title: "Peer")
        let initial = [SnippetGroup(name: "G", snippets: [target, peer])]
        XCTAssertEqual(store.saveGroups(initial), .saved)

        // Simulates an edit that lands after the resolver rendered its snapshot.
        let late = snippet(":late", title: "Added Elsewhere")
        var latest = store.loadGroups()
        latest[0].snippets.append(late)
        XCTAssertEqual(store.saveGroups(latest), .saved)

        XCTAssertEqual(
            store.resolveTriggerConflict(snippetID: target.id, action: .disable),
            .persisted
        )
        let saved = store.loadGroups().flatMap(\.snippets)
        XCTAssertEqual(saved.first(where: { $0.id == target.id })?.enabled, false)
        XCTAssertEqual(saved.first(where: { $0.id == peer.id }), peer)
        XCTAssertEqual(saved.first(where: { $0.id == late.id }), late)
        XCTAssertTrue(store.triggerConflicts().isEmpty, "Disabling either duplicate must actually resolve it.")
    }

    func testDeleteResolutionRemovesOnlyTheExactUUIDAndPreservesEverythingElse() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = snippet(":same", title: "Target")
        let peer = snippet(":same", title: "Peer")
        let sameHashIsNotAnIdentity = snippet(":other", title: "Unrelated")
        let groups = [SnippetGroup(name: "G", snippets: [target, peer, sameHashIsNotAnIdentity])]
        XCTAssertEqual(store.saveGroups(groups), .saved)

        XCTAssertEqual(
            store.resolveTriggerConflict(snippetID: target.id, action: .delete),
            .persisted
        )
        XCTAssertEqual(store.loadGroups().flatMap(\.snippets), [peer, sameHashIsNotAnIdentity])
    }

    func testRenderedTargetDisambiguatesDuplicateUUIDsWithoutDeletingTheFirstOccurrence() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let duplicateID = UUID()
        let first = snippet(":same", id: duplicateID, title: "First")
        let second = snippet(":same", id: duplicateID, title: "Second")
        let group = SnippetGroup(name: "G", snippets: [first, second])
        XCTAssertEqual(store.saveGroups([group]), .saved)

        let target = SnippetStore.TriggerConflictTarget(
            groupID: group.id,
            snippet: second,
            occurrence: 1
        )
        XCTAssertEqual(
            store.resolveTriggerConflict(target: target, action: .delete),
            .persisted
        )

        XCTAssertEqual(store.loadGroups().flatMap(\.snippets), [first])
    }

    func testRenderedTargetRejectsAnEditedOrAmbiguousDuplicateWithoutWriting() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("snippets.json")
        let duplicateID = UUID()
        let rendered = snippet(":same", id: duplicateID, title: "Rendered")
        let peer = snippet(":same", id: duplicateID, title: "Peer")
        let group = SnippetGroup(name: "G", snippets: [rendered, peer])
        XCTAssertEqual(store.saveGroups([group]), .saved)
        let target = SnippetStore.TriggerConflictTarget(
            groupID: group.id,
            snippet: rendered,
            occurrence: 0
        )

        var edited = store.loadGroups()
        edited[0].snippets[0].replacementText = "changed after the row rendered"
        XCTAssertEqual(store.saveGroups(edited), .saved)
        let beforeStaleAction = try Data(contentsOf: fileURL)
        XCTAssertEqual(
            store.resolveTriggerConflict(target: target, action: .delete),
            .targetUnavailable
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), beforeStaleAction)

        let identical = snippet(":identical", id: UUID(), title: "Same")
        let identicalGroup = SnippetGroup(name: "I", snippets: [identical, identical])
        XCTAssertEqual(store.saveGroups([identicalGroup]), .saved)
        let ambiguousTarget = SnippetStore.TriggerConflictTarget(
            groupID: identicalGroup.id,
            snippet: identical,
            occurrence: 0
        )
        let beforeAmbiguousAction = try Data(contentsOf: fileURL)
        XCTAssertEqual(
            store.resolveTriggerConflict(target: ambiguousTarget, action: .disable),
            .targetUnavailable
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), beforeAmbiguousAction)
    }

    func testUUIDOnlyResolutionRejectsMalformedDuplicateIdentity() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("snippets.json")
        let duplicateID = UUID()
        let first = snippet(":same", id: duplicateID, title: "First")
        let second = snippet(":same", id: duplicateID, title: "Second")
        XCTAssertEqual(
            store.saveGroups([SnippetGroup(name: "G", snippets: [first, second])]),
            .saved
        )
        let before = try Data(contentsOf: fileURL)

        XCTAssertEqual(
            store.resolveTriggerConflict(snippetID: duplicateID, action: .delete),
            .targetUnavailable
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), before)
    }

    func testMissingTargetDoesNotWriteOrReportSuccess() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("snippets.json")
        XCTAssertEqual(
            store.saveGroups([SnippetGroup(name: "G", snippets: [snippet(":one")])]),
            .saved
        )
        let before = try Data(contentsOf: fileURL)

        XCTAssertEqual(
            store.resolveTriggerConflict(snippetID: UUID(), action: .delete),
            .targetUnavailable
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), before)
    }

    func testRemoteChangeRefusalIsReturnedAndExternalBytesAreNotOverwritten() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("snippets.json")
        let target = snippet(":same", title: "Target")
        let peer = snippet(":same", title: "Peer")
        XCTAssertEqual(
            store.saveGroups([SnippetGroup(name: "Local", snippets: [target, peer])]),
            .saved
        )

        let external = [SnippetGroup(name: "External", snippets: [snippet(":external")])]
        let externalBytes = try SnippetStore.exportLibraryData(groups: external)
        try externalBytes.write(to: fileURL, options: .atomic)

        XCTAssertEqual(
            store.resolveTriggerConflict(snippetID: target.id, action: .disable),
            .refused(.blockedByRemoteChange)
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), externalBytes)
    }

    func testRenameTriggerPersistsAgainstLatestLibraryAndResolvesConflict() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = snippet(":same", title: "Target")
        let peer = snippet(":same", title: "Peer")
        let group = SnippetGroup(name: "G", snippets: [target, peer])
        XCTAssertEqual(store.saveGroups([group]), .saved)

        let conflictTarget = SnippetStore.TriggerConflictTarget(
            groupID: group.id,
            snippet: target,
            occurrence: 0
        )

        // Concurrent edit lands after the resolver snapshot was captured.
        let late = snippet(":late", title: "Added Elsewhere")
        var latest = store.loadGroups()
        latest[0].snippets.append(late)
        XCTAssertEqual(store.saveGroups(latest), .saved)

        XCTAssertEqual(
            store.resolveTriggerConflict(target: conflictTarget, action: .renameTrigger("  :unique  ")),
            .persisted
        )
        let saved = store.loadGroups().flatMap(\.snippets)
        XCTAssertEqual(saved.first(where: { $0.id == target.id })?.triggerKeyword, ":unique")
        XCTAssertEqual(saved.first(where: { $0.id == target.id })?.enabled, true)
        XCTAssertEqual(saved.first(where: { $0.id == peer.id }), peer)
        XCTAssertEqual(saved.first(where: { $0.id == late.id }), late)
        XCTAssertTrue(store.triggerConflicts().isEmpty, "Renaming one duplicate to a unique trigger must resolve the conflict.")
    }

    func testRenameTriggerRejectsStaleOrMovedTargetWithoutWriting() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("snippets.json")
        let target = snippet(":same", title: "Target")
        let peer = snippet(":same", title: "Peer")
        let groupA = SnippetGroup(name: "A", snippets: [target, peer])
        let groupB = SnippetGroup(name: "B", snippets: [])
        XCTAssertEqual(store.saveGroups([groupA, groupB]), .saved)

        let renderedTarget = SnippetStore.TriggerConflictTarget(
            groupID: groupA.id,
            snippet: target,
            occurrence: 0
        )

        // Move target to another group after rendering.
        var moved = store.loadGroups()
        let movedSnippet = moved[0].snippets.remove(at: 0)
        moved[1].snippets.append(movedSnippet)
        XCTAssertEqual(store.saveGroups(moved), .saved)
        let beforeMovedAttempt = try Data(contentsOf: fileURL)

        XCTAssertEqual(
            store.resolveTriggerConflict(target: renderedTarget, action: .renameTrigger(":moved")),
            .targetUnavailable
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), beforeMovedAttempt)

        // Edit target content in-place after rendering.
        let movedTarget = SnippetStore.TriggerConflictTarget(
            groupID: groupB.id,
            snippet: movedSnippet,
            occurrence: 0
        )
        var edited = store.loadGroups()
        edited[1].snippets[0].replacementText = "edited elsewhere"
        XCTAssertEqual(store.saveGroups(edited), .saved)
        let beforeEditedAttempt = try Data(contentsOf: fileURL)

        XCTAssertEqual(
            store.resolveTriggerConflict(target: movedTarget, action: .renameTrigger(":edited")),
            .targetUnavailable
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), beforeEditedAttempt)
    }

    func testRenameTriggerRefusesInvalidTriggersAndRemoteChangesWithoutWriting() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("snippets.json")
        let target = snippet(":same", title: "Target")
        let peer = snippet(":same", title: "Peer")
        let group = SnippetGroup(name: "Local", snippets: [target, peer])
        XCTAssertEqual(store.saveGroups([group]), .saved)
        let conflictTarget = SnippetStore.TriggerConflictTarget(
            groupID: group.id,
            snippet: target,
            occurrence: 0
        )
        let beforeInvalid = try Data(contentsOf: fileURL)

        // Over-length trigger is refused without writing.
        let overLength = ":" + String(repeating: "a", count: AbbreviationMatcher.matchableTriggerLimit)
        if case .refused(.failed) = store.resolveTriggerConflict(target: conflictTarget, action: .renameTrigger(overLength)) {
            // expected
        } else {
            XCTFail("Expected over-length renameTrigger to be refused")
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), beforeInvalid)

        // Remote file change is refused under rmwLock without overwriting external bytes.
        let external = [SnippetGroup(name: "External", snippets: [snippet(":external")])]
        let externalBytes = try SnippetStore.exportLibraryData(groups: external)
        try externalBytes.write(to: fileURL, options: .atomic)

        XCTAssertEqual(
            store.resolveTriggerConflict(target: conflictTarget, action: .renameTrigger(":unique")),
            .refused(.blockedByRemoteChange)
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), externalBytes)
    }

    func testRenameTriggerToEmptyConvertsConflictingSnippetToSearchOnly() {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        var target = snippet(":same", title: "Target")
        target.triggerAliases = [":alias"]
        let peer = snippet(":same", title: "Peer")
        let group = SnippetGroup(name: "Local", snippets: [target, peer])
        XCTAssertEqual(store.saveGroups([group]), .saved)
        let conflictTarget = SnippetStore.TriggerConflictTarget(
            groupID: group.id,
            snippet: target,
            occurrence: 0
        )

        XCTAssertEqual(
            store.resolveTriggerConflict(target: conflictTarget, action: .renameTrigger("   ")),
            .persisted
        )
        let updated = store.loadGroups().flatMap(\.snippets).first { $0.id == target.id }
        XCTAssertEqual(updated?.invocationMode, .searchOnly)
        XCTAssertEqual(updated?.triggerKeyword, "")
        XCTAssertEqual(updated?.triggerAliases, [])
        XCTAssertEqual(updated?.isRegexTrigger, false)
        XCTAssertEqual(updated?.isParameterizedTrigger, false)
        XCTAssertTrue(store.triggerConflicts().isEmpty)
    }

    func testTriggerConflictsEmitAccurateTriggerSlotsForPrimaryPlainAffixedAndMultiAliasSnippets() throws {
        let plainPeer = snippet(":thanks", title: "Thanks")
        let multiAlias = SnippetModel(
            title: "Thank you",
            triggerKeyword: ":ty",
            triggerAliases: [":cheers", ":thanks", ":thx"],
            replacementText: "Thank you"
        )
        let plainConflicts = SnippetStore.triggerConflicts(in: [
            SnippetGroup(name: "General", snippets: [plainPeer, multiAlias])
        ])
        let duplicate = try XCTUnwrap(plainConflicts.first { $0.kind == .duplicateTrigger })
        XCTAssertEqual(duplicate.snippetIDs, [plainPeer.id, multiAlias.id])
        XCTAssertEqual(duplicate.triggerSlots, [.primary, .alias(raw: ":thanks")])

        let affixedPeer = snippet("dev.ship!", title: "Affixed Peer")
        let affixedMulti = SnippetModel(
            title: "Deploy",
            triggerKeyword: "deploy",
            triggerAliases: ["release", "ship", "push"],
            replacementText: "Deploy"
        )
        let affixedConflicts = SnippetStore.triggerConflicts(in: [
            SnippetGroup(name: "Plain", snippets: [affixedPeer]),
            SnippetGroup(name: "Dev", snippets: [affixedMulti], triggerPrefix: "dev.", triggerSuffix: "!")
        ])
        let affixedDuplicate = try XCTUnwrap(affixedConflicts.first { $0.kind == .duplicateTrigger })
        XCTAssertEqual(affixedDuplicate.trigger, "dev.ship!")
        XCTAssertEqual(affixedDuplicate.snippetIDs, [affixedPeer.id, affixedMulti.id])
        XCTAssertEqual(affixedDuplicate.triggerSlots, [.primary, .alias(raw: "ship")])
    }

    private func assertOnlySiblingShadow(
        _ conflicts: [SnippetStore.TriggerConflict],
        of id: UUID,
        trigger: String,
        blocked: [String],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(conflicts.map(\.kind), [.prefixShadow], file: file, line: line)
        XCTAssertEqual(conflicts.first?.trigger, trigger, file: file, line: line)
        XCTAssertEqual(conflicts.first?.blockedTriggers, blocked, file: file, line: line)
        XCTAssertEqual(conflicts.first?.snippetIDs, [id, id], file: file, line: line)
    }

    func testRenameAliasAndRemoveAliasPersistExactSlotAndResolveConflict() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let peer = snippet(":thanks", title: "Thanks")
        let aliased = SnippetModel(
            title: "Thank you",
            triggerKeyword: ":ty",
            triggerAliases: [":cheers", ":thanks", ":thx"],
            replacementText: "Thank you"
        )
        let group = SnippetGroup(name: "G", snippets: [peer, aliased])
        XCTAssertEqual(store.saveGroups([group]), .saved)

        let renameTarget = SnippetStore.TriggerConflictTarget(
            groupID: group.id,
            snippet: aliased,
            occurrence: 0
        )
        XCTAssertEqual(
            store.resolveTriggerConflict(
                target: renameTarget,
                action: .rename(slot: .alias(raw: ":thanks"), to: "  :tyvm  ")
            ),
            .persisted
        )

        let afterRename = try XCTUnwrap(store.loadGroups().flatMap(\.snippets).first { $0.id == aliased.id })
        XCTAssertEqual(afterRename.triggerKeyword, ":ty")
        XCTAssertEqual(afterRename.triggerAliases, [":cheers", ":tyvm", ":thx"])
        // The cross-snippet duplicate is gone. What remains is real: `:ty` fires before its own
        // alias `:tyvm` can be finished (PR #392 reports sibling shadows).
        assertOnlySiblingShadow(store.triggerConflicts(), of: aliased.id, trigger: ":ty", blocked: [":tyvm"])

        // Remove an alias via .removeAlias while preserving the primary trigger and sibling aliases.
        let removeTarget = SnippetStore.TriggerConflictTarget(
            groupID: group.id,
            snippet: afterRename,
            occurrence: 0
        )
        XCTAssertEqual(
            store.resolveTriggerConflict(target: removeTarget, action: .removeAlias(":tyvm")),
            .persisted
        )
        let afterRemove = try XCTUnwrap(store.loadGroups().flatMap(\.snippets).first { $0.id == aliased.id })
        XCTAssertEqual(afterRemove.triggerKeyword, ":ty")
        XCTAssertEqual(afterRemove.triggerAliases, [":cheers", ":thx"])
        XCTAssertTrue(store.triggerConflicts().isEmpty)
    }

    func testResolveTriggerConflictValidatesGroupAffixedLengthForPrimaryAndAliasSlots() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("snippets.json")
        let aliased = SnippetModel(
            title: "Deploy",
            triggerKeyword: "deploy",
            triggerAliases: ["ship"],
            replacementText: "Deploy"
        )
        let group = SnippetGroup(
            name: "Dev",
            snippets: [aliased],
            triggerPrefix: "dev.",
            triggerSuffix: "!"
        )
        XCTAssertEqual(store.saveGroups([group]), .saved)
        let before = try Data(contentsOf: fileURL)

        let target = SnippetStore.TriggerConflictTarget(
            groupID: group.id,
            snippet: aliased,
            occurrence: 0
        )
        let affixOverhead = "dev.".count + "!".count
        let overEffectiveLimit = String(
            repeating: "x",
            count: AbbreviationMatcher.matchableTriggerLimit - affixOverhead + 1
        )
        XCTAssertLessThanOrEqual(overEffectiveLimit.count, AbbreviationMatcher.matchableTriggerLimit)

        if case .refused(.failed) = store.resolveTriggerConflict(
            target: target,
            action: .rename(slot: .primary, to: overEffectiveLimit)
        ) {
            // expected
        } else {
            XCTFail("Expected group-affixed primary rename exceeding effective limit to be refused")
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), before)

        if case .refused(.failed) = store.resolveTriggerConflict(
            target: target,
            action: .rename(slot: .alias(raw: "ship"), to: overEffectiveLimit)
        ) {
            // expected
        } else {
            XCTFail("Expected group-affixed alias rename exceeding effective limit to be refused")
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), before)
    }

    func testAliasResolutionRejectsStaleTargetsWithoutWriting() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("snippets.json")
        let aliased = SnippetModel(
            title: "Thank you",
            triggerKeyword: ":ty",
            triggerAliases: [":thanks"],
            replacementText: "Thank you"
        )
        let group = SnippetGroup(name: "G", snippets: [aliased])
        XCTAssertEqual(store.saveGroups([group]), .saved)
        let staleTarget = SnippetStore.TriggerConflictTarget(
            groupID: group.id,
            snippet: aliased,
            occurrence: 0
        )

        // Concurrent edit removes the alias after the conflict sheet rendered.
        var edited = store.loadGroups()
        edited[0].snippets[0].triggerAliases = [":other"]
        XCTAssertEqual(store.saveGroups(edited), .saved)
        let before = try Data(contentsOf: fileURL)

        XCTAssertEqual(
            store.resolveTriggerConflict(
                target: staleTarget,
                action: .rename(slot: .alias(raw: ":thanks"), to: ":tyvm")
            ),
            .targetUnavailable
        )
        XCTAssertEqual(
            store.resolveTriggerConflict(target: staleTarget, action: .removeAlias(":thanks")),
            .targetUnavailable
        )
        XCTAssertEqual(
            store.resolveTriggerConflict(
                snippetID: aliased.id,
                action: .rename(slot: .alias(raw: ":thanks"), to: ":tyvm")
            ),
            .targetUnavailable
        )
        XCTAssertEqual(
            store.resolveTriggerConflict(snippetID: aliased.id, action: .removeAlias(":thanks")),
            .targetUnavailable
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), before)
    }

    func testRenameAliasPersistsOnlyMatchingAliasAndResolvesConflict() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let peer = snippet(":thanks", title: "Peer")
        let target = SnippetModel(
            title: "Thank you",
            triggerKeyword: ":ty",
            triggerAliases: [":thanks", ":thx"],
            replacementText: "Thank you"
        )
        let group = SnippetGroup(name: "G", snippets: [peer, target])
        XCTAssertEqual(store.saveGroups([group]), .saved)

        let conflictTarget = SnippetStore.TriggerConflictTarget(
            groupID: group.id,
            snippet: target,
            occurrence: 0
        )

        // Concurrent edit lands after the resolver snapshot was captured.
        let late = snippet(":late", title: "Added Elsewhere")
        var latest = store.loadGroups()
        latest[0].snippets.append(late)
        XCTAssertEqual(store.saveGroups(latest), .saved)

        XCTAssertEqual(
            store.resolveTriggerConflict(
                target: conflictTarget,
                action: .rename(slot: .alias(raw: ":thanks"), to: "  :ty2  ")
            ),
            .persisted
        )
        let saved = store.loadGroups().flatMap(\.snippets)
        let updated = try XCTUnwrap(saved.first { $0.id == target.id })
        XCTAssertEqual(updated.triggerKeyword, ":ty")
        XCTAssertEqual(updated.triggerAliases, [":ty2", ":thx"])
        XCTAssertTrue(updated.enabled)
        XCTAssertEqual(saved.first { $0.id == peer.id }, peer)
        XCTAssertEqual(saved.first { $0.id == late.id }, late)
        assertOnlySiblingShadow(store.triggerConflicts(), of: target.id, trigger: ":ty", blocked: [":ty2"])
    }

    func testRenameAliasRefusesInvalidStaleAndMissingTargetsAndIsIdempotent() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("snippets.json")
        let peer = snippet(":thanks", title: "Peer")
        let target = SnippetModel(
            title: "Thank you",
            triggerKeyword: ":ty",
            triggerAliases: [":thanks", ":thx"],
            replacementText: "Thank you"
        )
        let group = SnippetGroup(name: "G", snippets: [peer, target])
        XCTAssertEqual(store.saveGroups([group]), .saved)
        let conflictTarget = SnippetStore.TriggerConflictTarget(
            groupID: group.id,
            snippet: target,
            occurrence: 0
        )
        let before = try Data(contentsOf: fileURL)

        // Empty target alias is refused without writing.
        if case .refused(.failed) = store.resolveTriggerConflict(
            target: conflictTarget,
            action: .rename(slot: .alias(raw: ":thanks"), to: "   ")
        ) {
            // expected
        } else {
            XCTFail("Expected empty renameAlias to be refused")
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), before)

        // Over-limit target alias is refused without writing.
        let overLength = ":" + String(repeating: "a", count: AbbreviationMatcher.matchableTriggerLimit)
        if case .refused(.failed) = store.resolveTriggerConflict(
            target: conflictTarget,
            action: .rename(slot: .alias(raw: ":thanks"), to: overLength)
        ) {
            // expected
        } else {
            XCTFail("Expected over-length renameAlias to be refused")
        }
        XCTAssertEqual(try Data(contentsOf: fileURL), before)

        // Idempotent when old and trimmed new alias are identical (no write).
        XCTAssertEqual(
            store.resolveTriggerConflict(
                target: conflictTarget,
                action: .rename(slot: .alias(raw: ":thanks"), to: " :thanks ")
            ),
            .persisted
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), before)

        // Unknown old alias when target alias is absent returns .targetUnavailable without writing.
        XCTAssertEqual(
            store.resolveTriggerConflict(
                target: conflictTarget,
                action: .rename(slot: .alias(raw: ":missing"), to: ":new")
            ),
            .targetUnavailable
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), before)

        // Idempotent when old alias is already gone and target alias is already present (UUID-only).
        XCTAssertEqual(
            store.resolveTriggerConflict(
                snippetID: target.id,
                action: .rename(slot: .alias(raw: ":thanks"), to: ":ty2")
            ),
            .persisted
        )
        let afterFirstRename = try Data(contentsOf: fileURL)
        // PR #485's slot model (kept over #483's): a repeat of the same alias rename names an alias
        // slot that no longer exists, so it is .targetUnavailable rather than #483's idempotent
        // .persisted. Either way it must not write.
        XCTAssertEqual(
            store.resolveTriggerConflict(
                snippetID: target.id,
                action: .rename(slot: .alias(raw: ":thanks"), to: ":ty2")
            ),
            .targetUnavailable
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), afterFirstRename)

        // Stale rendered target is rejected after the snippet changed.
        XCTAssertEqual(
            store.resolveTriggerConflict(
                target: conflictTarget,
                action: .rename(slot: .alias(raw: ":thanks"), to: ":ty3")
            ),
            .targetUnavailable
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), afterFirstRename)
    }

    func testRemoveAliasPersistsOnlyMatchingAliasHandlesStaleTargetsAndIsIdempotent() throws {
        let (store, directory) = temporaryStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("snippets.json")
        let peer = snippet(":thanks", title: "Peer")
        let target = SnippetModel(
            title: "Thank you",
            triggerKeyword: ":ty",
            triggerAliases: [":thanks", ":thx"],
            replacementText: "Thank you"
        )
        let group = SnippetGroup(name: "G", snippets: [peer, target])
        XCTAssertEqual(store.saveGroups([group]), .saved)
        let conflictTarget = SnippetStore.TriggerConflictTarget(
            groupID: group.id,
            snippet: target,
            occurrence: 0
        )

        XCTAssertEqual(
            store.resolveTriggerConflict(target: conflictTarget, action: .removeAlias(":thanks")),
            .persisted
        )
        let saved = store.loadGroups().flatMap(\.snippets)
        let updated = try XCTUnwrap(saved.first { $0.id == target.id })
        XCTAssertEqual(updated.triggerKeyword, ":ty")
        XCTAssertEqual(updated.triggerAliases, [":thx"])
        XCTAssertTrue(updated.enabled)
        XCTAssertTrue(store.triggerConflicts().isEmpty)

        // Removing an alias that is already absent never writes. PR #485's slot model (kept over
        // #483's) reports it as .targetUnavailable rather than #483's idempotent .persisted.
        let afterRemoval = try Data(contentsOf: fileURL)
        XCTAssertEqual(
            store.resolveTriggerConflict(snippetID: target.id, action: .removeAlias(":thanks")),
            .targetUnavailable
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), afterRemoval)

        // Stale rendered target is refused without writing.
        XCTAssertEqual(
            store.resolveTriggerConflict(target: conflictTarget, action: .removeAlias(":thx")),
            .targetUnavailable
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), afterRemoval)

        // Remote change refusal does not overwrite external bytes.
        let freshTarget = SnippetStore.TriggerConflictTarget(
            groupID: group.id,
            snippet: updated,
            occurrence: 0
        )
        let external = [SnippetGroup(name: "External", snippets: [snippet(":external")])]
        let externalBytes = try SnippetStore.exportLibraryData(groups: external)
        try externalBytes.write(to: fileURL, options: .atomic)

        XCTAssertEqual(
            store.resolveTriggerConflict(target: freshTarget, action: .removeAlias(":thx")),
            .refused(.blockedByRemoteChange)
        )
        XCTAssertEqual(try Data(contentsOf: fileURL), externalBytes)
    }
}
