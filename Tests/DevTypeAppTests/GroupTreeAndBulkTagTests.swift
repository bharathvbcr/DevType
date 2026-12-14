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

        let encodedSnippets = SnippetManagerDragPayload.encodeSnippetIDs(snippetIDs)
        XCTAssertEqual(SnippetManagerDragPayload.decodeSnippetIDs(encodedSnippets), snippetIDs)

        let encodedGroup = SnippetManagerDragPayload.encodeGroupID(groupID)
        XCTAssertEqual(SnippetManagerDragPayload.decodeGroupID(encodedGroup), groupID)

        XCTAssertNotEqual(SnippetManagerDragType.snippet, SnippetManagerDragType.group)
    }

    // MARK: - Sidebar Tags Index

    func testSidebarTagEntryAggregatesCaseInsensitivelyAndCountsUniqueSnippets() {
        let s1 = SnippetModel(title: "One", triggerKeyword: ";1", replacementText: "1", tags: ["Work", "work", "swift"])
        let s2 = SnippetModel(title: "Two", triggerKeyword: ";2", replacementText: "2", tags: ["work", "API"])
        let groups = [SnippetGroup(name: "G", snippets: [s1, s2])]

        let entries = SidebarTagEntry.build(from: groups)
        XCTAssertEqual(entries.map(\.normalizedKey), ["api", "swift", "work"])
        let workEntry = entries.first { $0.normalizedKey == "work" }
        XCTAssertEqual(workEntry?.count, 2, "Duplicate case-variant tags on one snippet should count once")
    }

    // MARK: - BulkTagEditPlan

    func testBulkTagEditPlanAddsAndRemovesCaseInsensitively() {
        let s1 = SnippetModel(title: "One", triggerKeyword: ";1", replacementText: "1", tags: ["Draft", "work"])
        let s2 = SnippetModel(title: "Two", triggerKeyword: ";2", replacementText: "2", tags: ["personal"])

        let options = BulkTagEditOptions(addTagsText: "urgent, Work, urgent", removeTagsText: "draft")
        let plan = BulkTagEditPlan.make(snippets: [s1, s2], options: options)

        XCTAssertEqual(plan.changedCount, 2)
        XCTAssertEqual(plan.updatedTagsByID[s1.id], ["work", "urgent"])
        XCTAssertEqual(plan.updatedTagsByID[s2.id], ["personal", "urgent", "Work"])
    }

    func testBulkTagEditPlanReportsNoChangesWhenInputsAreNoOps() {
        let s1 = SnippetModel(title: "One", triggerKeyword: ";1", replacementText: "1", tags: ["work"])
        let options = BulkTagEditOptions(addTagsText: "WORK", removeTagsText: "nonexistent")
        let plan = BulkTagEditPlan.make(snippets: [s1], options: options)

        XCTAssertFalse(plan.hasChanges)
        XCTAssertEqual(plan.changedCount, 0)
    }

    func testBulkTagEditPlanExistingTagsCollectsSortedUniqueTags() {
        let s1 = SnippetModel(title: "One", triggerKeyword: ";1", replacementText: "1", tags: ["beta", "Alpha"])
        let s2 = SnippetModel(title: "Two", triggerKeyword: ";2", replacementText: "2", tags: ["alpha", "gamma"])

        let existing = BulkTagEditPlan.existingTags(in: [s1, s2])
        XCTAssertEqual(existing, ["Alpha", "beta", "gamma"])
    }
}
