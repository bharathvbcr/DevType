import AppKit
import Carbon.HIToolbox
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

    // MARK: - Group Sidebar Export & Duplicate Actions

    @MainActor
    private func makeManager(
        groups: [SnippetGroup],
        mountedReadOnlyGroups: [SnippetGroup]? = nil
    ) throws -> (SnippetManagerViewController, NSWindow, SnippetStore) {
        _ = NSApplication.shared
        LocalizationManager.shared.language = .en

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("GroupTreeAndBulkTagTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("snippets.json")
        let suite = "GroupTreeAndBulkTagTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            SnippetManagerViewController.libraryOverride = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        }

        let store = SnippetStore(
            location: SnippetStore.Location(fileURL: file, expectsExistingLibrary: false),
            deviceDefaults: defaults,
            localSupportDirectory: dir,
            watcherFactory: { _ in nil }
        )
        XCTAssertTrue(store.saveGroups(groups).didSave)

        if let mountedReadOnlyGroups {
            let mountFile = dir.appendingPathComponent("Mounted/shared.json")
            try FileManager.default.createDirectory(
                at: mountFile.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(SnippetDocument(groups: mountedReadOnlyGroups))
            try data.write(to: mountFile, options: .atomic)

            let registry = MountedLibraryRegistry(fileURL: dir.appendingPathComponent("mounted-libraries.json"))
            let coordinator = LibraryMountCoordinator(
                registry: registry,
                supportRoot: dir.appendingPathComponent("MountSupport", isDirectory: true),
                watcherFactory: { _ in nil }
            )
            store.attachMountCoordinator(coordinator)
            _ = try coordinator.mount(url: mountFile, displayName: "Shared Team", accessMode: .readOnly)
        }

        SnippetManagerViewController.libraryOverride = store
        let controller = SnippetManagerViewController(restorationState: nil)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_180, height: 740),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 1_180, height: 740))
        window.layoutIfNeeded()
        controller.reloadGroups()
        return (controller, window, store)
    }

    @MainActor
    private func makeKeyEvent(
        character: String,
        keyCode: Int,
        modifiers: NSEvent.ModifierFlags,
        windowNumber: Int = 0
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: windowNumber,
                context: nil,
                characters: character,
                charactersIgnoringModifiers: character,
                isARepeat: false,
                keyCode: UInt16(keyCode)
            )
        )
    }

    @MainActor
    private func waitUntil(
        store: SnippetStore,
        timeout: TimeInterval = 5,
        condition: () -> Bool
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
        let finished = expectation(description: "group mutation finished")
        store.mutationQueue.async {
            DispatchQueue.main.async { finished.fulfill() }
        }
        wait(for: [finished], timeout: timeout)
    }

    @MainActor
    func testGroupContextMenuDisablesExportForEmptySubtreeAndEnablesWhenDescendantHasSnippet() throws {
        let emptyGroup = SnippetGroup(name: "Empty", snippets: [])
        let parentWithChildSnippet = SnippetGroup(name: "Parent", snippets: [])
        let childSnippet = SnippetModel(title: "Child", triggerKeyword: ";child", replacementText: "Body")
        let childGroup = SnippetGroup(
            name: "Child",
            snippets: [childSnippet],
            parentID: parentWithChildSnippet.id
        )

        let (controller, window, _) = try makeManager(
            groups: [emptyGroup, parentWithChildSnippet, childGroup]
        )
        defer { window.close() }

        let exportTitle = LocalizationManager.shared.s("manager.group.export")
        let duplicateTitle = LocalizationManager.shared.s("manager.group.duplicate")

        controller.selectSidebarRow(for: .group(emptyGroup.id))
        controller.menuNeedsUpdate(controller.groupContextMenu)
        let emptyExportItem = try XCTUnwrap(
            controller.groupContextMenu.items.first { $0.title == exportTitle }
        )
        XCTAssertFalse(emptyExportItem.isEnabled)
        let duplicateItem = try XCTUnwrap(
            controller.groupContextMenu.items.first { $0.title == duplicateTitle }
        )
        XCTAssertTrue(duplicateItem.isEnabled)
        XCTAssertEqual(duplicateItem.keyEquivalent, "d")
        XCTAssertEqual(duplicateItem.keyEquivalentModifierMask, [.command])

        controller.selectSidebarRow(for: .group(parentWithChildSnippet.id))
        controller.menuNeedsUpdate(controller.groupContextMenu)
        let parentExportItem = try XCTUnwrap(
            controller.groupContextMenu.items.first { $0.title == exportTitle }
        )
        XCTAssertTrue(parentExportItem.isEnabled)
        XCTAssertEqual(
            controller.exportableSnippetIDs(forGroupID: parentWithChildSnippet.id),
            Set([childSnippet.id])
        )
    }

    @MainActor
    func testDuplicateEditableGroupClonesSubtreeWithRemappedParentsAndDeduplicatedTriggers() throws {
        let parentSnippet = SnippetModel(title: "Sig", triggerKeyword: ";sig", replacementText: "Regards")
        let childSnippet = SnippetModel(title: "Sub", triggerKeyword: ";sub", replacementText: "Nested")
        let parent = SnippetGroup(
            name: "Work",
            symbol: "briefcase.fill",
            colorHex: "#F24A3D",
            snippets: [parentSnippet],
            triggerPrefix: "w."
        )
        let child = SnippetGroup(
            name: "Email",
            symbol: "envelope.fill",
            snippets: [childSnippet],
            parentID: parent.id
        )

        let (controller, window, store) = try makeManager(groups: [parent, child])
        defer { window.close() }

        controller.duplicateGroup(parent.id)
        waitUntil(store: store) { controller.groups.count == 4 }

        let clonedRoot = try XCTUnwrap(controller.groups.first { $0.name == "Work Copy" })
        let clonedChild = try XCTUnwrap(controller.groups.first { $0.name == "Email Copy" })

        XCTAssertNotEqual(clonedRoot.id, parent.id)
        XCTAssertNil(clonedRoot.parentID)
        XCTAssertNil(clonedRoot.mountOrigin)
        XCTAssertEqual(clonedRoot.symbol, "briefcase.fill")
        XCTAssertEqual(clonedRoot.colorHex, "#F24A3D")
        XCTAssertEqual(clonedRoot.triggerPrefix, "w.")
        XCTAssertEqual(clonedRoot.snippets.map(\.triggerKeyword), [";sig-copy"])
        XCTAssertNotEqual(clonedRoot.snippets.first?.id, parentSnippet.id)

        XCTAssertNotEqual(clonedChild.id, child.id)
        XCTAssertEqual(clonedChild.parentID, clonedRoot.id)
        XCTAssertNil(clonedChild.mountOrigin)
        XCTAssertEqual(clonedChild.snippets.map(\.triggerKeyword), [";sub-copy"])
        XCTAssertNotEqual(clonedChild.snippets.first?.id, childSnippet.id)
        XCTAssertEqual(controller.selectedGroupID, clonedRoot.id)
    }

    @MainActor
    func testDuplicateReadOnlyMountedGroupForksToEditableLocalCopyWithNilMountOrigin() throws {
        let localGroup = SnippetGroup(
            name: "Personal",
            snippets: [SnippetModel(title: "Me", triggerKeyword: ";me", replacementText: "Local")]
        )
        let mountedParent = SnippetGroup(
            name: "Team Playbooks",
            snippets: [SnippetModel(title: "Deploy", triggerKeyword: ";deploy", replacementText: "Run")]
        )
        let mountedChild = SnippetGroup(
            name: "Oncall",
            snippets: [SnippetModel(title: "Page", triggerKeyword: ";page", replacementText: "Ack")],
            parentID: mountedParent.id
        )

        let (controller, window, store) = try makeManager(
            groups: [localGroup],
            mountedReadOnlyGroups: [mountedParent, mountedChild]
        )
        defer { window.close() }

        controller.selectSidebarRow(for: .group(mountedParent.id))
        controller.menuNeedsUpdate(controller.groupContextMenu)

        let forkTitle = LocalizationManager.shared.s("manager.group.duplicateToLocal")
        let exportTitle = LocalizationManager.shared.s("manager.group.export")
        let forkItem = try XCTUnwrap(controller.groupContextMenu.items.first { $0.title == forkTitle })
        XCTAssertTrue(forkItem.isEnabled)
        XCTAssertEqual(forkItem.keyEquivalent, "d")
        XCTAssertEqual(forkItem.keyEquivalentModifierMask, [.command])
        let exportItem = try XCTUnwrap(controller.groupContextMenu.items.first { $0.title == exportTitle })
        XCTAssertTrue(exportItem.isEnabled)

        controller.duplicateGroup(mountedParent.id)
        waitUntil(store: store) {
            controller.groups.contains { $0.name == "Team Playbooks Copy" }
        }

        let forkedRoot = try XCTUnwrap(controller.groups.first { $0.name == "Team Playbooks Copy" })
        let forkedChild = try XCTUnwrap(controller.groups.first { $0.name == "Oncall Copy" })
        XCTAssertNil(forkedRoot.mountOrigin)
        XCTAssertFalse(forkedRoot.isMounted)
        XCTAssertFalse(forkedRoot.isReadOnly)
        XCTAssertNil(forkedRoot.parentID)
        XCTAssertEqual(forkedRoot.snippets.map(\.triggerKeyword), [";deploy-copy"])
        XCTAssertNil(forkedRoot.snippets.first?.mountOrigin)

        XCTAssertNil(forkedChild.mountOrigin)
        XCTAssertEqual(forkedChild.parentID, forkedRoot.id)
        XCTAssertEqual(forkedChild.snippets.map(\.triggerKeyword), [";page-copy"])

        let originalMounted = try XCTUnwrap(controller.groups.first { $0.id == mountedParent.id })
        XCTAssertTrue(originalMounted.isReadOnly)
    }

    @MainActor
    func testHandleGroupKeyDownCmdDDuplicatesSelectedGroupAndIgnoresNonGroupRows() throws {
        let alpha = SnippetGroup(
            name: "Alpha",
            snippets: [SnippetModel(title: "One", triggerKeyword: ";alpha", replacementText: "Value")]
        )
        let (controller, window, store) = try makeManager(groups: [alpha])
        defer { window.close() }

        let cmdD = try makeKeyEvent(
            character: "d",
            keyCode: kVK_ANSI_D,
            modifiers: [.command],
            windowNumber: window.windowNumber
        )

        controller.selectSidebarRow(for: .allSnippets)
        XCTAssertFalse(controller.handleGroupKeyDown(cmdD))

        controller.selectSidebarRow(for: .group(alpha.id))
        XCTAssertTrue(controller.handleGroupKeyDown(cmdD))
        waitUntil(store: store) {
            controller.groups.contains { $0.name == "Alpha Copy" }
        }

        let duplicate = try XCTUnwrap(controller.groups.first { $0.name == "Alpha Copy" })
        XCTAssertEqual(duplicate.snippets.map(\.triggerKeyword), [";alpha-copy"])
    }

    func testGroupExportAndDuplicateLocalizationKeysResolveInAllLanguages() {
        let keys = [
            "manager.group.export",
            "manager.group.duplicate",
            "manager.group.duplicateToLocal",
            "manager.undo.duplicateGroup"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(table[key], "Missing \(key) in \(language.rawValue)")
            }
        }
    }
}
