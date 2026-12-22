import AppKit
import Foundation
import XCTest
import ExpanderEngine
import SourceTreeTestSupport
@testable import DevTypeAppCore

final class ConflictResolverStateTests: XCTestCase {
    private func snippet(
        _ trigger: String,
        title: String,
        caseSensitive: Bool = false,
        id: UUID = UUID()
    ) -> SnippetModel {
        SnippetModel(
            id: id,
            title: title,
            triggerKeyword: trigger,
            replacementText: "Replacement for \(title)",
            isCaseSensitive: caseSensitive
        )
    }

    func testSnapshotProjectsEveryConflictingSnippetAndItsGroupFromOneLibraryValue() {
        let snippets = (1...5).map { snippet(":same", title: "Snippet \($0)") }
        let groups = [
            SnippetGroup(name: "One", snippets: Array(snippets[0...1])),
            SnippetGroup(name: "Two", snippets: Array(snippets[2...4])),
        ]

        let snapshot = ConflictResolverSnapshot(groups: groups, detectionEnabled: true)

        XCTAssertEqual(snapshot.conflictCount, 1)
        XCTAssertEqual(snapshot.affectedSnippetCount, 5)
        XCTAssertEqual(snapshot.rows.first?.items.map(\.snippet.id), snippets.map(\.id))
        XCTAssertEqual(snapshot.rows.first?.items.map(\.groupName), ["One", "One", "Two", "Two", "Two"])
        XCTAssertEqual(snapshot.rows.first?.affectedSnippetCount, 5)
    }

    func testAliasConflictRowNamesTheAliasAndRenameChecksTheSnippetsAliases() {
        let primary = snippet(":thanks", title: "Thanks")
        let aliased = SnippetModel(
            title: "Thank you",
            triggerKeyword: ":ty",
            triggerAliases: [":thanks"],
            replacementText: "Thank you"
        )
        let groups = [SnippetGroup(name: "G", snippets: [primary, aliased])]

        let snapshot = ConflictResolverSnapshot(groups: groups, detectionEnabled: true)
        let item = snapshot.rows.flatMap(\.items).first { $0.snippet.id == aliased.id }
        XCTAssertEqual(item?.triggerSlot, .alias(raw: ":thanks"))
        XCTAssertEqual(item?.effectiveTrigger, ":thanks")
        XCTAssertEqual(
            snapshot.rows.flatMap(\.items).first { $0.snippet.id == primary.id }?.triggerSlot,
            .primary
        )

        // Renaming the primary slot must still count the snippet's own aliases.
        let other = snippet(":other", title: "Other")
        let aliasedWithOther = SnippetModel(
            id: aliased.id,
            title: aliased.title,
            triggerKeyword: aliased.triggerKeyword,
            triggerAliases: [":other", ":alt"],
            replacementText: aliased.replacementText
        )
        let renameGroups = [SnippetGroup(name: "G", snippets: [other, aliasedWithOther])]
        let primaryValidation = ConflictInlineRenameValidator.validate(
            rawTrigger: ":fresh",
            slot: .primary,
            for: aliasedWithOther,
            in: renameGroups,
            detectionEnabled: true
        )
        XCTAssertFalse(primaryValidation.isValid, "the snippet's alias :other collides even after a primary rename")

        // Renaming the colliding alias slot replaces that alias in the candidate model.
        XCTAssertEqual(
            ConflictInlineRenameValidator.validate(
                rawTrigger: " :fresh ",
                slot: .alias(raw: ":other"),
                for: aliasedWithOther,
                in: renameGroups,
                detectionEnabled: true
            ),
            .valid(":fresh")
        )

        // Renaming the alias onto its own primary trigger or sibling alias is rejected.
        if case .conflict(let selfPrimaryConflict) = ConflictInlineRenameValidator.validate(
            rawTrigger: ":ty",
            slot: .alias(raw: ":other"),
            for: aliasedWithOther,
            in: renameGroups,
            detectionEnabled: true
        ) {
            XCTAssertEqual(selfPrimaryConflict.kind, .duplicateTrigger)
        } else {
            XCTFail("Expected alias colliding with primary trigger to fail validation")
        }

        if case .conflict(let siblingAliasConflict) = ConflictInlineRenameValidator.validate(
            rawTrigger: ":alt",
            slot: .alias(raw: ":other"),
            for: aliasedWithOther,
            in: renameGroups,
            detectionEnabled: true
        ) {
            XCTAssertEqual(siblingAliasConflict.kind, .duplicateTrigger)
        } else {
            XCTFail("Expected alias colliding with sibling alias to fail validation")
        }
    }

    func testSnapshotAndValidatorHandleGroupAffixedAndMultiAliasConflicts() throws {
        let affixedPeer = snippet("dev.ship!", title: "Peer")
        let multiAlias = SnippetModel(
            title: "Deploy",
            triggerKeyword: "deploy",
            triggerAliases: ["release", "ship", "push"],
            replacementText: "Deploy"
        )
        let affixedGroup = SnippetGroup(
            name: "Dev",
            snippets: [multiAlias],
            triggerPrefix: "dev.",
            triggerSuffix: "!"
        )
        let plainGroup = SnippetGroup(name: "Plain", snippets: [affixedPeer])
        let groups = [plainGroup, affixedGroup]

        let snapshot = ConflictResolverSnapshot(groups: groups, detectionEnabled: true)
        let row = try XCTUnwrap(snapshot.rows.first { $0.conflict.kind == .duplicateTrigger })
        let aliasItem = try XCTUnwrap(row.items.first { $0.snippet.id == multiAlias.id })
        XCTAssertEqual(aliasItem.triggerSlot, .alias(raw: "ship"))
        XCTAssertEqual(aliasItem.effectiveTrigger, "dev.ship!")

        // Effective length includes composed group affixes for both primary and alias slots.
        let affixOverhead = "dev.".count + "!".count
        let maxRaw = String(repeating: "a", count: AbbreviationMatcher.matchableTriggerLimit - affixOverhead)
        let overRaw = maxRaw + "b"

        XCTAssertEqual(
            ConflictInlineRenameValidator.validate(
                rawTrigger: maxRaw,
                slot: .alias(raw: "ship"),
                for: multiAlias,
                in: groups,
                detectionEnabled: true
            ),
            .valid(maxRaw)
        )
        XCTAssertEqual(
            ConflictInlineRenameValidator.validate(
                rawTrigger: overRaw,
                slot: .alias(raw: "ship"),
                for: multiAlias,
                in: groups,
                detectionEnabled: true
            ),
            .tooLong(limit: AbbreviationMatcher.matchableTriggerLimit)
        )
        XCTAssertEqual(
            ConflictInlineRenameValidator.validate(
                rawTrigger: overRaw,
                slot: .primary,
                for: multiAlias,
                in: groups,
                detectionEnabled: true
            ),
            .tooLong(limit: AbbreviationMatcher.matchableTriggerLimit)
        )
    }

    func testSnapshotDoesNotClaimConflictFreeWhenDetectionIsDisabled() {
        let snippets = [snippet(":same", title: "A"), snippet(":same", title: "B")]
        let snapshot = ConflictResolverSnapshot(
            groups: [SnippetGroup(name: "G", snippets: snippets)],
            detectionEnabled: false
        )

        XCTAssertFalse(snapshot.detectionEnabled)
        XCTAssertTrue(snapshot.rows.isEmpty)
        XCTAssertEqual(snapshot.emptyState, .detectionDisabled)
    }

    func testSnapshotRetainsDistinctOccurrenceTargetsForDuplicateUUIDs() throws {
        let duplicateID = UUID()
        let first = snippet(":same", title: "First", id: duplicateID)
        let second = snippet(":same", title: "Second", id: duplicateID)
        let group = SnippetGroup(name: "G", snippets: [first, second])

        let snapshot = ConflictResolverSnapshot(groups: [group], detectionEnabled: true)
        let row = try XCTUnwrap(snapshot.rows.first { $0.conflict.kind == .duplicateTrigger })

        XCTAssertEqual(snapshot.affectedSnippetCount, 2)
        XCTAssertEqual(row.items.map(\.target.occurrence), [0, 1])
        XCTAssertEqual(row.items.map(\.target.groupID), [group.id, group.id])
    }

    func testWinnerProjectionMatchesEachConflictKindInsteadOfBlindlyChoosingFirst() throws {
        let insensitive = snippet(":Hi", title: "Insensitive", caseSensitive: false)
        let sensitive = snippet(":Hi", title: "Sensitive", caseSensitive: true)
        let empty = snippet("", title: "Draft")
        let searchOnlyEmpty = SnippetModel(
            title: "Search Only Draft",
            triggerKeyword: "",
            replacementText: "Search only",
            invocationMode: .searchOnly
        )
        let short = snippet("`go", title: "Short")
        let long = snippet("`going", title: "Long")
        let duplicateA = snippet(":dup", title: "First")
        let duplicateB = snippet(":dup", title: "Second")
        let snapshot = ConflictResolverSnapshot(
            groups: [SnippetGroup(name: "G", snippets: [
                insensitive, sensitive, empty, searchOnlyEmpty, short, long, duplicateA, duplicateB
            ])],
            detectionEnabled: true,
            picksConflicts: false
        )

        let emptyRow = try XCTUnwrap(snapshot.rows.first { $0.conflict.kind == .emptyTrigger })
        XCTAssertEqual(emptyRow.items.map(\.snippet.id), [empty.id])
        XCTAssertEqual(emptyRow.items.map(\.isWinner), [false])

        let caseRow = try XCTUnwrap(snapshot.rows.first { $0.conflict.kind == .caseShadow })
        XCTAssertEqual(caseRow.items.map(\.snippet.id), [insensitive.id, sensitive.id])
        XCTAssertEqual(caseRow.items.map(\.isWinner), [false, true])

        let prefixRow = try XCTUnwrap(snapshot.rows.first { $0.conflict.kind == .prefixShadow })
        XCTAssertEqual(prefixRow.items.map(\.snippet.id), [short.id, long.id])
        XCTAssertEqual(prefixRow.items.map(\.isWinner), [true, false])

        let duplicateRow = try XCTUnwrap(snapshot.rows.first {
            $0.conflict.kind == .duplicateTrigger && $0.conflict.trigger == ":dup"
        })
        XCTAssertEqual(duplicateRow.items.map(\.snippet.id), [duplicateA.id, duplicateB.id])
        XCTAssertEqual(duplicateRow.items.map(\.isWinner), [true, false])
    }

    func testSharedTriggersAskInsteadOfNamingAWinnerWhileThePickerIsOn() throws {
        let duplicates = [snippet(":dup", title: "First"), snippet(":dup", title: "Second")]
        let mixedCase = [snippet(":Hi", title: "Any case"), snippet(":Hi", title: "Exact", caseSensitive: true)]
        let prefix = [snippet("`go", title: "Short"), snippet("`going", title: "Long")]
        let snapshot = ConflictResolverSnapshot(
            groups: [SnippetGroup(name: "G", snippets: duplicates + mixedCase + prefix)],
            detectionEnabled: true,
            picksConflicts: true
        )

        func outcomes(_ kind: SnippetStore.TriggerConflict.Kind) throws -> [ConflictResolverSnapshot.Outcome] {
            try XCTUnwrap(snapshot.rows.first { $0.conflict.kind == kind }).items.map(\.outcome)
        }
        XCTAssertEqual(try outcomes(.duplicateTrigger), [.asks, .asks])
        XCTAssertEqual(try outcomes(.caseShadow), [.asks, .asks])
        XCTAssertEqual(try outcomes(.prefixShadow), [.wins, .shadowed], "the picker never sees a prefix conflict")
    }

    /// The badge must agree with the matcher, including when the later snippet is the one that fires.
    func testPickerOutcomesAgreeWithTheMatcher() throws {
        func make(_ title: String, _ mode: ExpansionDelimiterMode) -> SnippetModel {
            var model = snippet(":dup", title: title)
            model.delimiterModeOverride = mode
            return model
        }
        let cases: [([ExpansionDelimiterMode], [ConflictResolverSnapshot.Outcome])] = [
            ([.keepDelimiter, .immediate], [.shadowed, .wins]),
            ([.immediate, .abandonDelimiter], [.wins, .shadowed]),
            ([.keepDelimiter, .abandonDelimiter], [.asks, .asks]),
            ([.immediate, .keepDelimiter, .immediate], [.asks, .shadowed, .asks]),
        ]
        for (modes, expected) in cases {
            let snippets = modes.enumerated().map { make("S\($0.offset)", $0.element) }
            let snapshot = ConflictResolverSnapshot(
                groups: [SnippetGroup(name: "G", snippets: snippets)],
                detectionEnabled: true,
                picksConflicts: true
            )
            let row = try XCTUnwrap(snapshot.rows.first { $0.conflict.kind == .duplicateTrigger })
            XCTAssertEqual(row.items.map(\.outcome), expected, "\(modes)")

            let matcher = AbbreviationMatcher(snippets: snippets)
            let typed = Array(modes.contains(.immediate) ? ":dup" : ":dup ")
            let match = try XCTUnwrap(matcher.match(characters: typed))
            let fired = Set([match.snippet.id] + match.additionalCandidates.map(\.id))
            let marked = Set(row.items.filter { $0.outcome != .shadowed }.map(\.snippet.id))
            XCTAssertEqual(fired, marked, "\(modes)")
        }
    }

    func testDynamicRowHeightGrowsForEveryRenderedSnippetAndIsBoundedForEmptyInput() {
        let empty = ConflictResolverLayout.rowHeight(snippetCount: 0)
        let one = ConflictResolverLayout.rowHeight(snippetCount: 1)
        let five = ConflictResolverLayout.rowHeight(snippetCount: 5)
        let fifty = ConflictResolverLayout.rowHeight(snippetCount: 50)

        XCTAssertEqual(empty, ConflictResolverLayout.emptyRowHeight)
        XCTAssertGreaterThan(one, empty)
        XCTAssertEqual(
            five - one,
            4 * (ConflictResolverLayout.snippetRowHeight + ConflictResolverLayout.snippetSpacing)
        )
        XCTAssertGreaterThanOrEqual(
            one,
            ConflictResolverLayout.headerRowHeight + ConflictResolverLayout.snippetRowHeight
        )
        XCTAssertGreaterThan(fifty, five)
        XCTAssertTrue(fifty.isFinite)

        let expandedOne = ConflictResolverLayout.rowHeight(snippetCount: 1, hasExpandedInlineRename: true)
        XCTAssertEqual(expandedOne - one, ConflictResolverLayout.inlineRenameExtraHeight)
        XCTAssertEqual(
            ConflictResolverLayout.snippetItemHeight(isRenaming: true)
                - ConflictResolverLayout.snippetItemHeight(isRenaming: false),
            ConflictResolverLayout.inlineRenameExtraHeight
        )
    }

    func testInlineRenameValidatorBlocksEmptyOverLengthAndConflictingTriggers() {
        let target = snippet(":dup", title: "Target")
        let duplicatePeer = snippet(":dup", title: "Peer")
        let sensitivePeer = snippet(":Case", title: "Sensitive", caseSensitive: true)
        let prefixPeer = snippet("`go", title: "Short")
        let groups = [SnippetGroup(name: "G", snippets: [target, duplicatePeer, sensitivePeer, prefixPeer])]

        XCTAssertEqual(
            ConflictInlineRenameValidator.validate(rawTrigger: "   ", for: target, in: groups, detectionEnabled: true),
            .empty
        )

        let tooLong = ":" + String(repeating: "x", count: AbbreviationMatcher.matchableTriggerLimit)
        XCTAssertEqual(
            ConflictInlineRenameValidator.validate(rawTrigger: tooLong, for: target, in: groups, detectionEnabled: true),
            .tooLong(limit: AbbreviationMatcher.matchableTriggerLimit)
        )

        if case .conflict(let conflict) = ConflictInlineRenameValidator.validate(
            rawTrigger: ":dup", for: target, in: groups, detectionEnabled: true
        ) {
            XCTAssertEqual(conflict.kind, .duplicateTrigger)
        } else {
            XCTFail("Expected duplicateTrigger conflict")
        }

        if case .conflict(let conflict) = ConflictInlineRenameValidator.validate(
            rawTrigger: ":case", for: target, in: groups, detectionEnabled: true
        ) {
            XCTAssertEqual(conflict.kind, .caseShadow)
        } else {
            XCTFail("Expected caseShadow conflict")
        }

        if case .conflict(let conflict) = ConflictInlineRenameValidator.validate(
            rawTrigger: "`going", for: target, in: groups, detectionEnabled: true
        ) {
            XCTAssertEqual(conflict.kind, .prefixShadow)
        } else {
            XCTFail("Expected prefixShadow conflict")
        }

        XCTAssertEqual(
            ConflictInlineRenameValidator.validate(rawTrigger: " :unique ", for: target, in: groups, detectionEnabled: true),
            .valid(":unique")
        )
    }

    func testConflictResolverCopyExistsInEveryLanguage() {
        let required = [
            "conflict.resolver.summary.other",
            "conflict.resolver.affected.other",
            "conflict.resolver.disabled",
            "conflict.resolver.noTrigger",
            "conflict.resolver.group",
            "conflict.resolver.stale.title",
            "conflict.resolver.stale.message",
            "conflict.resolver.resolving",
            "conflict.resolver.badge.winner",
            "conflict.resolver.badge.shadowed",
            "conflict.resolver.badge.asks",
            "conflict.resolver.badge.unusable",
            "conflict.resolver.badge.alias",
            "conflict.resolver.ax.table",
            "conflict.resolver.ax.item",
            "conflict.resolver.ax.item.alias",
            "conflict.resolver.ax.updated.other",
            "conflict.resolver.ax.resolvedAll",
            "conflict.resolver.ax.rename",
            "conflict.resolver.ax.renameAlias",
            "conflict.resolver.ax.edit",
            "conflict.resolver.ax.renameField",
            "conflict.resolver.ax.renameAliasField",
            "conflict.resolver.ax.saveRename",
            "conflict.resolver.ax.saveRenameAlias",
            "conflict.resolver.ax.cancelRename",
            "conflict.resolver.ax.cancelRenameAlias",
            "conflict.resolver.ax.removeAlias",
            "conflict.resolver.ax.disable",
            "conflict.resolver.ax.delete",
            "conflict.action.rename",
            "conflict.action.renameAlias",
            "conflict.action.removeAlias",
            "conflict.action.edit",
            "conflict.action.save"
        ]

        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in required {
                XCTAssertNotNil(table[key], "\(language.rawValue) is missing \(key)")
            }
        }
        let english = LocalizationManager.stringTable(for: .en)
        XCTAssertNotNil(english["conflict.resolver.summary.one"])
        XCTAssertNotNil(english["conflict.resolver.affected.one"])
        XCTAssertNotNil(english["conflict.resolver.ax.updated.one"])
    }

    func testActionTargetForwardsTheCompleteOccurrenceIdentityWithoutNarrowing() {
        let id = UUID(uuidString: "01234567-89AB-CDEF-0123-456789ABCDEF")!
        let groupID = UUID()
        let snippet = snippet(":same", title: "Second", id: id)
        let conflictTarget = SnippetStore.TriggerConflictTarget(
            groupID: groupID,
            snippet: snippet,
            occurrence: 1
        )
        var received: SnippetStore.TriggerConflictTarget?
        let target = ConflictSnippetActionTarget(target: conflictTarget) { received = $0 }

        target.invoke(NSButton())

        XCTAssertEqual(target.conflictTarget, conflictTarget)
        XCTAssertEqual(received, conflictTarget)
    }

    func testControllerSourceUsesExactActionIdentityConfirmationAndDynamicCompleteRows() throws {
        let source = try SourceTree.text("Sources/DevTypeAppCore/SnippetConflictResolverSheet.swift")

        XCTAssertFalse(source.contains("prefix(3)"), "The resolver must render the complete conflict.")
        XCTAssertFalse(source.contains(".id.hashValue"), "A hash is not a unique action identity.")
        XCTAssertFalse(source.contains("sender.tag"), "Button tags must not decode snippet identity.")
        XCTAssertFalse(source.contains(".tag ="), "Button tags must not encode snippet identity.")
        XCTAssertTrue(source.contains("ConflictSnippetActionTarget(target:"))
        XCTAssertTrue(source.contains("DevTypeAlert.confirm("))
        XCTAssertTrue(source.contains("destructive: true"))
        XCTAssertTrue(source.contains("heightOfRow row:"))
        XCTAssertTrue(source.contains("case .refused(let outcome):"))
        XCTAssertTrue(source.contains("case .failed(let reason):"))
        XCTAssertTrue(source.contains("conflict.action.rename"))
        XCTAssertTrue(source.contains("conflict.action.renameAlias"))
        XCTAssertTrue(source.contains("conflict.action.removeAlias"))
        XCTAssertTrue(source.contains("conflict.action.edit"))
        XCTAssertTrue(source.contains("SnippetEditorSheet.present("))
        XCTAssertTrue(source.contains(".rename(slot:"))
        XCTAssertTrue(source.contains(".removeAlias("))

        let prefs = try SourceTree.text("Sources/DevTypeAppCore/Preferences/SnippetsPreferencesViewController.swift")
        XCTAssertTrue(prefs.contains("stats.insight.conflicts.action"))
        XCTAssertTrue(prefs.contains("SnippetConflictResolverSheet.present("))

        let home = try SourceTree.text("Sources/DevTypeAppCore/HomeViewController.swift")
        XCTAssertTrue(home.contains("stats.insight.conflicts.action"))
        XCTAssertTrue(home.contains("SnippetConflictResolverSheet.present("))
    }

    func testInlineRenameValidatorSupportsAliasScopedValidationAndGroupAffixes() {
        let peer = snippet(":thanks", title: "Thanks")
        let secondaryPeer = snippet(":other", title: "Other")
        let aliased = SnippetModel(
            title: "Thank you",
            triggerKeyword: ":ty",
            triggerAliases: [":thanks", ":thx"],
            replacementText: "Thank you"
        )
        let groups = [SnippetGroup(name: "G", snippets: [peer, secondaryPeer, aliased])]

        XCTAssertEqual(
            ConflictInlineRenameValidator.validate(
                rawTrigger: "  :grat  ",
                slot: .alias(raw: ":thanks"),
                for: aliased,
                in: groups,
                detectionEnabled: true
            ),
            .valid(":grat")
        )

        // The immediate primary `:ty` fires before a longer sibling alias can ever be typed.
        if case .conflict(let shadowed) = ConflictInlineRenameValidator.validate(
            rawTrigger: ":ty2",
            slot: .alias(raw: ":thanks"),
            for: aliased,
            in: groups,
            detectionEnabled: true
        ) {
            XCTAssertEqual(shadowed.kind, .prefixShadow)
            XCTAssertEqual(shadowed.blockedTriggers, [":ty2"])
        } else {
            XCTFail("Expected the primary trigger to shadow a longer alias")
        }

        XCTAssertEqual(
            ConflictInlineRenameValidator.validate(
                rawTrigger: "   ",
                slot: .alias(raw: ":thanks"),
                for: aliased,
                in: groups,
                detectionEnabled: true
            ),
            .empty
        )

        if case .conflict(let conflict) = ConflictInlineRenameValidator.validate(
            rawTrigger: ":other",
            slot: .alias(raw: ":thanks"),
            for: aliased,
            in: groups,
            detectionEnabled: true
        ) {
            XCTAssertEqual(conflict.kind, .duplicateTrigger)
        } else {
            XCTFail("Expected duplicateTrigger conflict when renaming alias onto another snippet's trigger")
        }

        // Another unresolved colliding alias on the same snippet still blocks Save.
        let doubleConflict = SnippetModel(
            id: aliased.id,
            title: aliased.title,
            triggerKeyword: aliased.triggerKeyword,
            triggerAliases: [":thanks", ":other"],
            replacementText: aliased.replacementText
        )
        let doubleConflictGroups = [SnippetGroup(name: "G", snippets: [peer, secondaryPeer, doubleConflict])]
        if case .conflict(let conflict) = ConflictInlineRenameValidator.validate(
            rawTrigger: ":ty2",
            slot: .alias(raw: ":thanks"),
            for: doubleConflict,
            in: doubleConflictGroups,
            detectionEnabled: true
        ) {
            XCTAssertEqual(conflict.kind, .duplicateTrigger)
            XCTAssertEqual(conflict.trigger, ":other")
        } else {
            XCTFail("Expected remaining colliding alias to keep validation in conflict")
        }

        // Effective alias length includes composed group affixes.
        let prefixedSnippet = SnippetModel(
            title: "Prefixed",
            triggerKeyword: "ok",
            triggerAliases: ["dup"],
            replacementText: "OK"
        )
        let prefixedGroup = SnippetGroup(name: "Work", snippets: [prefixedSnippet], triggerPrefix: ":work.")
        let nearLimit = String(repeating: "a", count: AbbreviationMatcher.matchableTriggerLimit - 2)
        XCTAssertEqual(
            ConflictInlineRenameValidator.validate(
                rawTrigger: nearLimit,
                slot: .alias(raw: "dup"),
                for: prefixedSnippet,
                in: [prefixedGroup],
                detectionEnabled: true
            ),
            .tooLong(limit: AbbreviationMatcher.matchableTriggerLimit)
        )
    }
}
