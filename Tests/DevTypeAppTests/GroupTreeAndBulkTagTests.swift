import Foundation
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

final class GroupTreeAndBulkTagTests: XCTestCase {

    // MARK: - Search Score Ranking

    func testSnippetManagerFilterReturnsScoreOrderedIDs() {
        SnippetSearch.invalidateIndexCache()
        defer { SnippetSearch.invalidateIndexCache() }

        let exactTrigger = SnippetModel(
            title: "Standup",
            triggerKeyword: "deploy",
            replacementText: "Run deploy script"
        )
        let bodyMentionOnly = SnippetModel(
            title: "Notes",
            triggerKeyword: ";notes",
            replacementText: "Remember to deploy on Friday after review"
        )
        let groups = [SnippetGroup(name: "Ops", snippets: [bodyMentionOnly, exactTrigger])]

        let ordered = SnippetManagerFilter.matchingIDs(in: groups, query: "deploy")
        XCTAssertEqual(ordered.first, exactTrigger.id, "Exact trigger match should outrank body-only match")
        XCTAssertEqual(Set(ordered), Set([exactTrigger.id, bodyMentionOnly.id]))
    }

    // MARK: - Drag Payload Separation

    func testDragPayloadsRoundTripAndDoNotCollide() {
        let snippetIDs = [UUID(), UUID()]
        let groupID = UUID()

        let snippetItems = snippetIDs.map { SnippetManagerDragPayload.makeSnippetItem(id: $0) }
        XCTAssertEqual(SnippetManagerDragPayload.snippetIDs(from: snippetItems), snippetIDs)

        let groupItem = SnippetManagerDragPayload.makeGroupItem(id: groupID)
        XCTAssertEqual(SnippetManagerDragPayload.groupID(from: [groupItem]), groupID)

        // A snippet drag never reads as a group drag, and vice versa.
        XCTAssertNil(SnippetManagerDragPayload.groupID(from: snippetItems))
        XCTAssertTrue(SnippetManagerDragPayload.snippetIDs(from: [groupItem]).isEmpty)
        XCTAssertNotEqual(SnippetManagerDragType.snippet, SnippetManagerDragType.group)
    }

    // MARK: - Sidebar Tags Index

    func testSidebarTagEntryAggregatesCaseInsensitivelyAndCountsUniqueSnippets() {
        let s1 = SnippetModel(title: "One", triggerKeyword: ";1", replacementText: "1", tags: ["Work", "work", "swift"])
        let s2 = SnippetModel(title: "Two", triggerKeyword: ";2", replacementText: "2", tags: ["work", "API"])
        let groups = [SnippetGroup(name: "G", snippets: [s1, s2])]

        let entries = SidebarTagEntry.build(from: groups)
        // Most-used first, then by name; case variants fold into one entry.
        XCTAssertEqual(entries.map { $0.name.lowercased() }, ["work", "api", "swift"])
        let workEntry = entries.first { $0.name.lowercased() == "work" }
        XCTAssertEqual(workEntry?.count, 2, "Duplicate case-variant tags on one snippet should count once")
    }

    // MARK: - BulkTagEditPlan

    func testBulkTagEditPlanAddsAndRemovesCaseInsensitively() {
        let s1 = SnippetModel(title: "One", triggerKeyword: ";1", replacementText: "1", tags: ["Draft", "work"])
        let s2 = SnippetModel(title: "Two", triggerKeyword: ";2", replacementText: "2", tags: ["personal"])

        let plan = BulkTagEditPlan.make(snippets: [s1, s2], addInput: "urgent, Work, urgent", removeInput: "draft")

        XCTAssertEqual(plan.tagsToAdd, ["urgent", "Work"])
        XCTAssertEqual(plan.tagsToRemove, ["draft"])
        XCTAssertEqual(plan.changedCount, 2)
        XCTAssertTrue(plan.canApply)
        XCTAssertEqual(
            BulkTagEditPlan.apply(to: s1.tags, add: plan.tagsToAdd, remove: plan.tagsToRemove),
            ["work", "urgent"]
        )
        XCTAssertEqual(
            BulkTagEditPlan.apply(to: s2.tags, add: plan.tagsToAdd, remove: plan.tagsToRemove),
            ["personal", "urgent", "Work"]
        )
    }

    func testBulkTagEditPlanReportsNoChangesWhenInputsAreNoOps() {
        let s1 = SnippetModel(title: "One", triggerKeyword: ";1", replacementText: "1", tags: ["work"])
        let plan = BulkTagEditPlan.make(snippets: [s1], addInput: "WORK", removeInput: "nonexistent")

        XCTAssertFalse(plan.canApply)
        XCTAssertEqual(plan.changedCount, 0)
    }

    func testBulkTagEditPlanExistingTagsCollectsSortedUniqueTags() {
        let s1 = SnippetModel(title: "One", triggerKeyword: ";1", replacementText: "1", tags: ["beta", "Alpha"])
        let s2 = SnippetModel(title: "Two", triggerKeyword: ";2", replacementText: "2", tags: ["alpha", "gamma"])

        let existing = BulkTagEditPlan.existingTags(in: [s1, s2])
        XCTAssertEqual(existing, ["Alpha", "beta", "gamma"])
    }
}
