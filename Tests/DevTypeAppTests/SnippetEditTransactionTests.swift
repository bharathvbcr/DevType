import Foundation
import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

final class SnippetEditTransactionTests: XCTestCase {
    private final class Resources {
        var events: [String] = []
        var images: Set<String> = []
        var secrets: [UUID: String] = [:]
        var importedPath = "staged.png"
        var failImageImport = false
        var failSecretStore = false
        var failSecretRemove = false
        var imageDeleteFailuresRemaining = 0
        var protectedSecretIDs: [UUID] = []

        func access() -> SnippetEditResourceAccess {
            SnippetEditResourceAccess(
                importImage: { [self] _ in
                    events.append("image.import")
                    guard !failImageImport else { return .failure(.unavailable) }
                    images.insert(importedPath)
                    return .success(importedPath)
                },
                deleteImage: { [self] path in
                    events.append("image.delete:\(path)")
                    if imageDeleteFailuresRemaining > 0 {
                        imageDeleteFailuresRemaining -= 1
                        return .failure(.unavailable)
                    }
                    images.remove(path)
                    return .success(())
                },
                readSecret: { [self] id in
                    events.append("secret.read")
                    if let value = secrets[id] { return .value(value) }
                    return .missing
                },
                storeSecret: { [self] value, id in
                    events.append("secret.store:\(value)")
                    guard !failSecretStore else { return .failure(.unavailable) }
                    secrets[id] = value
                    return .success(())
                },
                removeSecret: { [self] id in
                    events.append("secret.remove")
                    guard !failSecretRemove else { return .failure(.unavailable) }
                    secrets.removeValue(forKey: id)
                    return .success(())
                },
                protectSecretFromOrphanPurge: { [self] id in
                    events.append("secret.protect")
                    protectedSecretIDs.append(id)
                    return nil
                }
            )
        }
    }

    private func snippet(
        id: UUID = UUID(),
        imagePath: String = "",
        isSecret: Bool = false,
        replacement: String = "body"
    ) -> SnippetModel {
        SnippetModel(
            id: id,
            title: "Example",
            triggerKeyword: ":example",
            replacementText: replacement,
            imagePath: imagePath,
            isSecret: isSecret
        )
    }

    private func receipt(
        _ resources: Resources,
        outcome: SnippetStore.SaveOutcome = .saved,
        rollbackOutcome: SnippetStore.SaveOutcome = .saved,
        captured: ((SnippetModel) -> Void)? = nil
    ) -> (SnippetModel, UUID?) -> SnippetEditorPersistenceReceipt {
        { candidate, _ in
            resources.events.append("library.persist")
            captured?(candidate)
            return SnippetEditorPersistenceReceipt(
                outcome: outcome,
                rollback: {
                    resources.events.append("library.rollback")
                    return rollbackOutcome
                },
                finalize: { resources.events.append("library.finalize") }
            )
        }
    }

    func testNewImageStagesBeforePersistenceAndFinalizesWithoutCleanup() {
        let resources = Resources()
        let transaction = SnippetEditTransaction(resources: resources.access())
        var persisted: SnippetModel?

        let outcome = transaction.save(
            snippet: snippet(replacement: ""),
            existing: nil,
            pickedImageURL: URL(fileURLWithPath: "/tmp/source.png"),
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources, captured: { persisted = $0 })
        )

        XCTAssertEqual(outcome, .committed)
        XCTAssertEqual(persisted?.imagePath, "staged.png")
        XCTAssertEqual(resources.images, ["staged.png"])
        XCTAssertEqual(resources.events, ["image.import", "library.persist", "library.finalize"])
    }

    func testImageReplacementDeletesOldAttachmentOnlyAfterPersistenceLands() {
        let resources = Resources()
        resources.images = ["old.png"]
        let old = snippet(imagePath: "old.png", replacement: "")
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: old,
            existing: old,
            pickedImageURL: URL(fileURLWithPath: "/tmp/source.png"),
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources)
        )

        XCTAssertEqual(outcome, .committed)
        XCTAssertEqual(resources.images, ["staged.png"])
        XCTAssertEqual(
            resources.events,
            ["image.import", "library.persist", "image.delete:old.png", "library.finalize"]
        )
    }

    func testImageRemovalDeletesOldAttachmentOnlyAfterPersistenceLands() {
        let resources = Resources()
        resources.images = ["old.png"]
        let old = snippet(imagePath: "old.png", replacement: "")
        var candidate = old
        candidate.imagePath = ""
        candidate.replacementText = "now text"
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: candidate,
            existing: old,
            pickedImageURL: nil,
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources)
        )

        XCTAssertEqual(outcome, .committed)
        XCTAssertTrue(resources.images.isEmpty)
        XCTAssertEqual(
            resources.events,
            ["library.persist", "image.delete:old.png", "library.finalize"]
        )
    }

    func testSecretCreateStagesValueBeforePersistence() {
        let resources = Resources()
        let id = UUID()
        var candidate = snippet(id: id, replacement: "")
        candidate.isSecret = true
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: candidate,
            existing: nil,
            pickedImageURL: nil,
            secretIntent: .set("new value"),
            groupID: nil,
            persist: receipt(resources)
        )

        XCTAssertEqual(outcome, .committed)
        XCTAssertEqual(resources.secrets[id], "new value")
        XCTAssertEqual(resources.protectedSecretIDs, [id])
        XCTAssertEqual(
            resources.events,
            ["secret.protect", "secret.read", "secret.store:new value", "library.persist", "library.finalize"]
        )
    }

    func testUnchangedSecretProtectsBeforeReadAndRefusesAnAbsentValue() {
        let resources = Resources()
        let id = UUID()
        let old = snippet(id: id, isSecret: true, replacement: "")
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: old,
            existing: old,
            pickedImageURL: nil,
            secretIntent: .unchanged,
            groupID: nil,
            persist: { _, _ in
                XCTFail("An absent unchanged secret must not be published.")
                return .refused(.failed("unexpected"))
            }
        )

        XCTAssertEqual(outcome, .failed(.secretRead))
        XCTAssertEqual(resources.protectedSecretIDs, [id])
        XCTAssertEqual(resources.events, ["secret.protect", "secret.read"])
    }

    func testSecretUpdateRestoresPriorValueWhenSaveIsRefused() {
        let resources = Resources()
        let id = UUID()
        resources.secrets[id] = "prior value"
        let old = snippet(id: id, isSecret: true, replacement: "")
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: old,
            existing: old,
            pickedImageURL: nil,
            secretIntent: .set("replacement value"),
            groupID: nil,
            persist: receipt(resources, outcome: .blockedByRemoteChange)
        )

        XCTAssertEqual(outcome, .failed(.persistence(.blockedByRemoteChange)))
        XCTAssertEqual(resources.secrets[id], "prior value")
        XCTAssertEqual(
            resources.events,
            [
                "secret.protect", "secret.read", "secret.store:replacement value", "library.persist",
                "secret.read", "secret.store:prior value"
            ]
        )
    }

    func testSecretRemovalWaitsUntilPersistenceLands() {
        let resources = Resources()
        let id = UUID()
        resources.secrets[id] = "prior value"
        let old = snippet(id: id, isSecret: true, replacement: "")
        var candidate = old
        candidate.isSecret = false
        candidate.replacementText = "ordinary"
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: candidate,
            existing: old,
            pickedImageURL: nil,
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources)
        )

        XCTAssertEqual(outcome, .committed)
        XCTAssertNil(resources.secrets[id])
        XCTAssertEqual(
            resources.events,
            ["secret.protect", "library.persist", "secret.remove", "library.finalize"]
        )
    }

    func testSaveRefusalRollsBackNewImageAndDoesNotFinalizeHost() {
        let resources = Resources()
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: snippet(replacement: ""),
            existing: nil,
            pickedImageURL: URL(fileURLWithPath: "/tmp/source.png"),
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources, outcome: .blockedByNewerSchema)
        )

        XCTAssertEqual(outcome, .failed(.persistence(.blockedByNewerSchema)))
        XCTAssertTrue(resources.images.isEmpty)
        XCTAssertEqual(
            resources.events,
            ["image.import", "library.persist", "image.delete:staged.png"]
        )
    }

    func testKeychainWriteFailureStopsBeforeLibraryPersistence() {
        let resources = Resources()
        resources.failSecretStore = true
        var candidate = snippet(replacement: "")
        candidate.isSecret = true
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: candidate,
            existing: nil,
            pickedImageURL: nil,
            secretIntent: .set("new value"),
            groupID: nil,
            persist: { _, _ in
                XCTFail("Persistence must not run after a Keychain failure")
                return .refused(.failed("unexpected"))
            }
        )

        XCTAssertEqual(outcome, .failed(.secretWrite))
        XCTAssertTrue(resources.images.isEmpty)
        XCTAssertEqual(resources.events, ["secret.protect", "secret.read", "secret.store:new value", "secret.read"])
    }

    func testImageImportFailureStopsBeforePersistenceWithoutCreatingAnAsset() {
        let resources = Resources()
        resources.failImageImport = true
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: snippet(replacement: ""),
            existing: nil,
            pickedImageURL: URL(fileURLWithPath: "/tmp/source.png"),
            secretIntent: .remove,
            groupID: nil,
            persist: { _, _ in
                XCTFail("Persistence must not run after an image staging failure")
                return .refused(.failed("unexpected"))
            }
        )

        XCTAssertEqual(outcome, .failed(.imageStaging))
        XCTAssertTrue(resources.images.isEmpty)
        XCTAssertEqual(resources.events, ["image.import"])
    }

    func testKeychainRemovalFailureRestoresPreviousLibraryAndKeepsSecret() {
        let resources = Resources()
        resources.failSecretRemove = true
        let id = UUID()
        resources.secrets[id] = "prior value"
        let old = snippet(id: id, isSecret: true, replacement: "")
        var candidate = old
        candidate.isSecret = false
        candidate.replacementText = "ordinary"
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: candidate,
            existing: old,
            pickedImageURL: nil,
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources)
        )

        XCTAssertEqual(outcome, .failed(.commitCleanup))
        XCTAssertEqual(resources.secrets[id], "prior value")
        XCTAssertEqual(
            resources.events,
            ["secret.protect", "library.persist", "secret.remove", "library.rollback"]
        )
    }

    func testRollbackFailureIsRetainedAndCancelRetriesCleanupInsteadOfLeakingStage() {
        let resources = Resources()
        resources.imageDeleteFailuresRemaining = 1
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: snippet(replacement: ""),
            existing: nil,
            pickedImageURL: URL(fileURLWithPath: "/tmp/source.png"),
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources, outcome: .failed("disk refused"))
        )

        XCTAssertEqual(outcome, .failed(.rollback))
        XCTAssertEqual(resources.images, ["staged.png"])
        XCTAssertEqual(transaction.cancel(), .clean)
        XCTAssertTrue(resources.images.isEmpty)
        XCTAssertEqual(
            resources.events,
            [
                "image.import", "library.persist", "image.delete:staged.png",
                "image.delete:staged.png"
            ]
        )
    }

    func testCommitCleanupFailureRestoresLibraryThenRollsBackNewResources() {
        let resources = Resources()
        resources.images = ["old.png"]
        // First delete (old attachment) fails; deleting the new stage succeeds.
        resources.imageDeleteFailuresRemaining = 1
        let old = snippet(imagePath: "old.png", replacement: "")
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: old,
            existing: old,
            pickedImageURL: URL(fileURLWithPath: "/tmp/source.png"),
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources)
        )

        XCTAssertEqual(outcome, .failed(.commitCleanup))
        XCTAssertEqual(resources.images, ["old.png"])
        XCTAssertEqual(
            resources.events,
            [
                "image.import", "library.persist", "image.delete:old.png",
                "library.rollback", "image.delete:staged.png"
            ]
        )
    }

    func testLibraryRollbackFailureKeepsCommittedResourcesAndFinalizesActualLibraryState() {
        let resources = Resources()
        resources.images = ["old.png"]
        resources.imageDeleteFailuresRemaining = 1
        let old = snippet(imagePath: "old.png", replacement: "")
        let transaction = SnippetEditTransaction(resources: resources.access())

        let outcome = transaction.save(
            snippet: old,
            existing: old,
            pickedImageURL: URL(fileURLWithPath: "/tmp/source.png"),
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources, rollbackOutcome: .failed("rollback refused"))
        )

        XCTAssertEqual(outcome, .committedWithWarning(.libraryRollback))
        XCTAssertEqual(resources.images, ["old.png", "staged.png"])
        XCTAssertEqual(
            resources.events,
            [
                "image.import", "library.persist", "image.delete:old.png",
                "library.rollback", "library.finalize"
            ]
        )
    }

    func testCancelBeforeSaveTouchesNoResourcesOrPersistence() {
        let resources = Resources()
        let transaction = SnippetEditTransaction(resources: resources.access())

        XCTAssertEqual(transaction.cancel(), .clean)
        XCTAssertTrue(resources.events.isEmpty)
        XCTAssertTrue(resources.images.isEmpty)
        XCTAssertTrue(resources.secrets.isEmpty)
    }

    func testLibraryEditMovesAnExistingSnippetWithoutMutatingInput() throws {
        let firstID = UUID()
        let secondID = UUID()
        let original = snippet()
        let groups = [
            SnippetGroup(id: firstID, name: "First", snippets: [original]),
            SnippetGroup(id: secondID, name: "Second")
        ]
        var edited = original
        edited.title = "Edited"

        let result = try XCTUnwrap(
            SnippetLibraryEdit.applying(
                snippet: edited,
                existingID: original.id,
                chosenGroupID: secondID,
                fallbackGroupID: firstID,
                to: groups
            )
        )

        XCTAssertEqual(groups[0].snippets, [original])
        XCTAssertTrue(result[0].snippets.isEmpty)
        XCTAssertEqual(result[1].snippets, [edited])
        XCTAssertNil(
            SnippetLibraryEdit.applying(
                snippet: edited,
                existingID: UUID(),
                chosenGroupID: secondID,
                fallbackGroupID: firstID,
                to: groups
            )
        )
    }

    func testModelOnlyUndoIsRefusedWhenItCouldNotRestoreAResource() {
        let text = snippet()
        let image = snippet(imagePath: "image.png", replacement: "")
        let secret = snippet(isSecret: true, replacement: "")

        XCTAssertTrue(SnippetLibraryEdit.supportsModelOnlyUndo(existing: nil, candidate: text))
        XCTAssertFalse(SnippetLibraryEdit.supportsModelOnlyUndo(existing: nil, candidate: image))
        XCTAssertFalse(SnippetLibraryEdit.supportsModelOnlyUndo(existing: nil, candidate: secret))
        XCTAssertTrue(SnippetLibraryEdit.supportsModelOnlyUndo(existing: image, candidate: image))

        var removedImage = image
        removedImage.imagePath = ""
        removedImage.replacementText = "text"
        XCTAssertFalse(SnippetLibraryEdit.supportsModelOnlyUndo(existing: image, candidate: removedImage))

        var changedSecret = secret
        changedSecret.title = "Renamed"
        XCTAssertFalse(SnippetLibraryEdit.supportsModelOnlyUndo(existing: secret, candidate: changedSecret))
    }

    // Secrets now have their own editor. Pin the stronger isolation invariants in place
    // of the retired snippet/secret toggle's draft round-trip contract.
    func testCreatingSecretPreservesOrdinaryReplacement() {
        let original = snippet()
        var groups = [SnippetGroup(name: "General", snippets: [original])]
        XCTAssertTrue(SecretLibraryEdit.applying(SecretModel(title: "Login"), replacing: nil, to: &groups))
        XCTAssertEqual(SnippetDocument(groups: groups).groups[0].snippets, [original])
    }

    func testEditingSecretPreservesOrdinaryEdits() {
        let secret = SecretModel(title: "Login")
        var updated = secret
        updated.title = "Renamed"
        var original = snippet()
        original.replacementText = "edited draft"
        var groups = SnippetDocument(groups: [SnippetGroup(name: "General", snippets: [original])],
                                     secrets: [secret]).transactionGroups
        XCTAssertTrue(SecretLibraryEdit.applying(updated, replacing: secret, to: &groups))
        XCTAssertEqual(SnippetDocument(groups: groups).groups[0].snippets, [original])
        XCTAssertEqual(SnippetDocument(groups: groups).secrets, [updated])
    }

    func testCreatingSecretCannotConvertOrRemoveImage() {
        var image = snippet()
        image.imagePath = "existing.png"
        var groups = [SnippetGroup(name: "Images", snippets: [image])]
        let before = groups
        XCTAssertFalse(SecretLibraryEdit.applying(SecretModel(id: image.id, title: "Login"),
                                                 replacing: nil, to: &groups))
        XCTAssertEqual(groups, before)
        XCTAssertTrue(SecretLibraryEdit.applying(SecretModel(title: "Login"), replacing: nil, to: &groups))
        XCTAssertEqual(SnippetDocument(groups: groups).groups, before)
    }

    func testCanonicalTriggerValidationFindsExactCaseAndPrefixConflicts() throws {
        let exact = snippet()
        var caseSensitive = snippet()
        caseSensitive.triggerKeyword = ":Mixed"
        caseSensitive.isCaseSensitive = true
        var prefix = snippet()
        prefix.triggerKeyword = "`short"
        prefix.requireWordBoundary = true
        let groups = [SnippetGroup(name: "Existing", snippets: [exact, caseSensitive, prefix])]

        XCTAssertEqual(
            SnippetTriggerAuthoringValidator.conflict(
                trigger: exact.triggerKeyword,
                caseSensitive: exact.isCaseSensitive,
                requireWordBoundary: exact.requireWordBoundary,
                groupID: nil,
                excludingID: nil,
                groups: groups,
                detectionEnabled: true,
                ignoreGroupAffixes: false
            )?.kind,
            .duplicateTrigger
        )
        XCTAssertEqual(
            SnippetTriggerAuthoringValidator.conflict(
                trigger: ":mixed",
                caseSensitive: false,
                requireWordBoundary: true,
                groupID: nil,
                excludingID: nil,
                groups: groups,
                detectionEnabled: true,
                ignoreGroupAffixes: false
            )?.kind,
            .caseShadow
        )
        let prefixConflict = try XCTUnwrap(
            SnippetTriggerAuthoringValidator.conflict(
                trigger: "`shorter",
                caseSensitive: false,
                requireWordBoundary: true,
                groupID: nil,
                excludingID: nil,
                groups: groups,
                detectionEnabled: true,
                ignoreGroupAffixes: false
            )
        )
        XCTAssertEqual(prefixConflict.kind, .prefixShadow)
        XCTAssertEqual(prefixConflict.trigger, "`short")
        XCTAssertEqual(prefixConflict.blockedTriggers, ["`shorter"])
    }

    func testCanonicalTriggerValidationExcludesTheSnippetBeingEdited() {
        let existing = snippet()
        let groups = [SnippetGroup(name: "Existing", snippets: [existing])]

        XCTAssertNil(
            SnippetTriggerAuthoringValidator.conflict(
                trigger: existing.triggerKeyword,
                caseSensitive: existing.isCaseSensitive,
                requireWordBoundary: existing.requireWordBoundary,
                groupID: nil,
                excludingID: existing.id,
                groups: groups,
                detectionEnabled: true,
                ignoreGroupAffixes: false
            )
        )
    }

    func testCanonicalTriggerValidationHasOneExplicitGlobalOptOut() {
        let existing = snippet()
        let groups = [SnippetGroup(name: "Existing", snippets: [existing])]

        XCTAssertNil(
            SnippetTriggerAuthoringValidator.conflict(
                trigger: existing.triggerKeyword,
                caseSensitive: existing.isCaseSensitive,
                requireWordBoundary: existing.requireWordBoundary,
                groupID: nil,
                excludingID: nil,
                groups: groups,
                detectionEnabled: false,
                ignoreGroupAffixes: false
            )
        )
    }

    func testCanonicalTriggerValidationSkipsDisabledAndSecretCandidatesAndPopulatesBlockedTriggers() throws {
        let shadower = SnippetModel(title: "Short", triggerKeyword: "`sig", replacementText: "x")
        let otherLong = SnippetModel(title: "Other", triggerKeyword: "`signal", replacementText: "x")
        let disabledGroup = SnippetGroup(
            name: "Disabled",
            enabled: false,
            snippets: [SnippetModel(title: "Off", triggerKeyword: ":dup", replacementText: "x")]
        )
        let activeGroup = SnippetGroup(name: "Active", enabled: true, snippets: [shadower, otherLong])
        let groups = [disabledGroup, activeGroup]

        XCTAssertNil(
            SnippetTriggerAuthoringValidator.conflict(
                trigger: ":dup",
                caseSensitive: false,
                requireWordBoundary: true,
                groupID: nil,
                enabled: true,
                excludingID: nil,
                groups: groups,
                detectionEnabled: true,
                ignoreGroupAffixes: false
            )
        )
        XCTAssertNil(
            SnippetTriggerAuthoringValidator.conflict(
                trigger: "`sig",
                caseSensitive: false,
                requireWordBoundary: true,
                groupID: nil,
                enabled: false,
                excludingID: nil,
                groups: groups,
                detectionEnabled: true,
                ignoreGroupAffixes: false
            )
        )
        let secretCandidate = SnippetModel(
            title: "Secret",
            triggerKeyword: "`sig",
            replacementText: "",
            isSecret: true
        )
        XCTAssertNil(
            SnippetTriggerAuthoringValidator.conflict(
                for: secretCandidate,
                excludingID: nil,
                groups: groups,
                groupID: nil,
                detectionEnabled: true
            )
        )

        let prefixConflict = try XCTUnwrap(
            SnippetTriggerAuthoringValidator.conflict(
                trigger: "`signature",
                caseSensitive: false,
                requireWordBoundary: true,
                groupID: nil,
                excludingID: nil,
                groups: groups,
                detectionEnabled: true,
                ignoreGroupAffixes: false
            )
        )
        XCTAssertEqual(prefixConflict.kind, .prefixShadow)
        XCTAssertEqual(prefixConflict.trigger, "`sig")
        XCTAssertEqual(prefixConflict.blockedTriggers, ["`signal", "`signature"])
        XCTAssertEqual(prefixConflict.blockedTriggerSummary, "`signal, `signature")
    }

    func testCanonicalTriggerValidationMatchesWholeLibraryAcrossRandomizedLibraries() {
        struct SeededGenerator: RandomNumberGenerator {
            private var state: UInt64
            init(seed: UInt64) { self.state = seed }
            mutating func next() -> UInt64 {
                state &+= 0x9E3779B97F4A7C15
                var z = state
                z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
                z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
                return z ^ (z >> 31)
            }
        }

        func priority(_ kind: SnippetStore.TriggerConflict.Kind) -> Int {
            switch kind {
            case .emptyTrigger: return 0
            case .duplicateTrigger: return 1
            case .caseShadow: return 2
            case .prefixShadow: return 3
            }
        }

        func referenceConflict(
            for candidate: SnippetModel,
            excludingID: UUID?,
            groups: [SnippetGroup]
        ) -> SnippetStore.TriggerConflict? {
            // The library scan decides what takes part: it reports a blank typed-mode trigger as
            // `.emptyTrigger` (PR #516) and ignores secrets and search-only snippets.
            guard candidate.enabled else { return nil }
            var probe = groups.map { group -> SnippetGroup in
                var copy = group
                copy.snippets.removeAll { item in
                    item.id == candidate.id || (excludingID != nil && item.id == excludingID)
                }
                return copy
            }
            if let enabledIndex = probe.firstIndex(where: \.enabled) {
                probe[enabledIndex].snippets.append(candidate)
            } else {
                let name = probe.first?.name ?? SnippetDocument.defaultGroupName
                probe.append(SnippetGroup(name: name, enabled: true, snippets: [candidate]))
            }
            return SnippetStore.triggerConflicts(in: probe)
                .filter { $0.snippetIDs.contains(candidate.id) }
                .sorted {
                    let left = priority($0.kind)
                    let right = priority($1.kind)
                    if left != right { return left < right }
                    return $0.trigger < $1.trigger
                }
                .first
        }

        var rng = SeededGenerator(seed: 0xA11CE_2026)
        let pool = [
            "", "`s", "`S", "`sig", "`Sig", "`SIG", "`signal", "`Signature",
            ":x", ":X", ":xy", "word", "Word", "wording",
        ]

        for iteration in 0..<100 {
            let groupCount = Int.random(in: 0...3, using: &rng)
            var groups: [SnippetGroup] = []
            var existingIDs: [UUID] = []
            for g in 0..<groupCount {
                let count = Int.random(in: 0...8, using: &rng)
                var items: [SnippetModel] = []
                for s in 0..<count {
                    let isSecret = Int.random(in: 0..<10, using: &rng) == 0
                    let item = SnippetModel(
                        title: "G\(g)S\(s)",
                        triggerKeyword: pool.randomElement(using: &rng)!,
                        replacementText: isSecret ? "" : "body",
                        isCaseSensitive: Bool.random(using: &rng),
                        requireWordBoundary: Bool.random(using: &rng),
                        enabled: Int.random(in: 0..<5, using: &rng) != 0,
                        isSecret: isSecret
                    )
                    items.append(item)
                    existingIDs.append(item.id)
                }
                groups.append(SnippetGroup(
                    name: "Group\(g)",
                    enabled: Int.random(in: 0..<4, using: &rng) != 0,
                    snippets: items
                ))
            }

            let excludingID = (Bool.random(using: &rng) && !existingIDs.isEmpty)
                ? existingIDs.randomElement(using: &rng)
                : nil
            let candidate = SnippetModel(
                id: excludingID ?? UUID(),
                title: "Editor draft",
                triggerKeyword: pool.randomElement(using: &rng)!,
                replacementText: "Editor draft",
                isCaseSensitive: Bool.random(using: &rng),
                requireWordBoundary: Bool.random(using: &rng),
                enabled: Int.random(in: 0..<8, using: &rng) != 0
            )

            let expected = referenceConflict(for: candidate, excludingID: excludingID, groups: groups)
            let actual = SnippetTriggerAuthoringValidator.conflict(
                for: candidate,
                excludingID: excludingID,
                groups: groups,
                groupID: nil,
                detectionEnabled: true
            )

            XCTAssertEqual(actual?.kind, expected?.kind, "kind mismatch at iteration \(iteration)")
            XCTAssertEqual(actual?.trigger, expected?.trigger, "trigger mismatch at iteration \(iteration)")
            XCTAssertEqual(
                actual?.blockedTriggers,
                expected?.blockedTriggers,
                "blockedTriggers mismatch at iteration \(iteration)"
            )
            XCTAssertEqual(
                actual.map { Set($0.snippetIDs) },
                expected.map { Set($0.snippetIDs) },
                "snippetIDs mismatch at iteration \(iteration)"
            )
            if expected?.kind == .prefixShadow {
                XCTAssertEqual(
                    actual?.snippetIDs.first,
                    expected?.snippetIDs.first,
                    "shadower ID mismatch at iteration \(iteration)"
                )
            }
        }
    }

    func testLibraryMutationRefusesTriggerConflictEvenWithoutHostPrevalidation() {
        let existing = snippet()
        var colliding = snippet()
        colliding.triggerKeyword = existing.triggerKeyword.uppercased()
        colliding.isCaseSensitive = false
        let groups = [SnippetGroup(name: "Existing", snippets: [existing])]

        XCTAssertNil(
            SnippetLibraryEdit.applying(
                snippet: colliding,
                existingID: nil,
                chosenGroupID: groups[0].id,
                fallbackGroupID: groups[0].id,
                to: groups,
                conflictDetectionEnabled: true
            )
        )
    }

    func testLibraryEditCommitsCreateAndEditInSecondaryPrefixedGroup() throws {
        let primaryExisting = SnippetModel(title: "Primary", triggerKeyword: "sel", replacementText: "PRIMARY")
        let secondaryExisting = SnippetModel(title: "Secondary", triggerKeyword: "upd", replacementText: "UPDATE")
        let primaryGroup = SnippetGroup(
            name: "General",
            snippets: [primaryExisting],
            triggerPrefix: ":g."
        )
        let secondaryGroup = SnippetGroup(
            name: "Work",
            snippets: [secondaryExisting],
            triggerPrefix: ":w."
        )
        let groups = [primaryGroup, secondaryGroup]

        // Creating a snippet with raw trigger "sel" in secondaryGroup composes to ":w.sel",
        // which does not conflict with primaryGroup's ":g.sel".
        let created = SnippetModel(title: "Work Select", triggerKeyword: "sel", replacementText: "SELECT")
        let afterCreate = try XCTUnwrap(
            SnippetLibraryEdit.applying(
                snippet: created,
                existingID: nil,
                chosenGroupID: secondaryGroup.id,
                fallbackGroupID: primaryGroup.id,
                to: groups,
                conflictDetectionEnabled: true
            )
        )
        XCTAssertEqual(afterCreate[1].snippets.map(\.id), [secondaryExisting.id, created.id])

        // Editing an existing snippet in secondaryGroup to raw trigger "sel" (when primaryGroup
        // already has ":g.sel") also validates against secondaryGroup and commits cleanly.
        var edited = secondaryExisting
        edited.triggerKeyword = "sel"
        let afterEdit = try XCTUnwrap(
            SnippetLibraryEdit.applying(
                snippet: edited,
                existingID: secondaryExisting.id,
                chosenGroupID: secondaryGroup.id,
                fallbackGroupID: primaryGroup.id,
                to: groups,
                conflictDetectionEnabled: true
            )
        )
        XCTAssertEqual(afterEdit[1].snippets.first?.triggerKeyword, "sel")
    }

    func testLibraryEditCommitsCreateAndMoveIntoDisabledDestinationGroup() throws {
        let activeExisting = SnippetModel(title: "Active", triggerKeyword: ":dup", replacementText: "A")
        let movable = SnippetModel(title: "Movable", triggerKeyword: ":other", replacementText: "B")
        let activeGroup = SnippetGroup(name: "Active", enabled: true, snippets: [activeExisting, movable])
        let disabledGroup = SnippetGroup(name: "Archive", enabled: false)
        let groups = [activeGroup, disabledGroup]

        // Creating a snippet with a duplicate trigger inside a disabled group must succeed.
        let createdInDisabled = SnippetModel(title: "Archived", triggerKeyword: ":dup", replacementText: "C")
        let afterCreate = try XCTUnwrap(
            SnippetLibraryEdit.applying(
                snippet: createdInDisabled,
                existingID: nil,
                chosenGroupID: disabledGroup.id,
                fallbackGroupID: activeGroup.id,
                to: groups,
                conflictDetectionEnabled: true
            )
        )
        XCTAssertEqual(afterCreate[1].snippets, [createdInDisabled])

        // Moving an existing snippet into a disabled group while renaming it to a colliding trigger
        // must validate against the disabled destination group and succeed.
        var moved = movable
        moved.triggerKeyword = ":dup"
        let afterMove = try XCTUnwrap(
            SnippetLibraryEdit.applying(
                snippet: moved,
                existingID: movable.id,
                chosenGroupID: disabledGroup.id,
                fallbackGroupID: activeGroup.id,
                to: groups,
                conflictDetectionEnabled: true
            )
        )
        XCTAssertEqual(afterMove[0].snippets, [activeExisting])
        XCTAssertEqual(afterMove[1].snippets, [moved])
    }

    func testAuthoringEvaluatorHandlesGroupPrefixedParameterizedTriggersAndCompilesIntoMatcher() throws {
        let prGroup = SnippetGroup(name: "GitHub", triggerPrefix: "pr")
        let evaluation = SnippetTriggerAuthoringEvaluator.evaluate(
            rawTrigger: "{num:digits}",
            isCaseSensitive: false,
            requireWordBoundary: true,
            excludingID: nil,
            groupID: prGroup.id,
            ignoreGroupAffixes: false,
            groups: [prGroup],
            detectionEnabled: true
        )

        XCTAssertEqual(evaluation.effectiveTrigger, "pr{num:digits}")
        XCTAssertTrue(evaluation.isParameterizedTrigger)
        XCTAssertEqual(evaluation.validation, .valid)

        // Saving with the evaluator's isParameterizedTrigger flag must register in ParameterizedTriggerMatcher
        // after SnippetStore.expandableSnippets composes the group prefix.
        let saved = SnippetModel(
            title: "PR Link",
            triggerKeyword: evaluation.trimmedTrigger,
            replacementText: "https://example.com/pull/{{num}}",
            requireWordBoundary: true,
            isParameterizedTrigger: evaluation.isParameterizedTrigger
        )
        let after = try XCTUnwrap(
            SnippetLibraryEdit.applying(
                snippet: saved,
                existingID: nil,
                chosenGroupID: prGroup.id,
                fallbackGroupID: prGroup.id,
                to: [prGroup],
                conflictDetectionEnabled: true
            )
        )
        let expandable = SnippetStore.expandableSnippets(in: after)
        let matcher = ParameterizedTriggerMatcher(snippets: expandable)
        XCTAssertEqual(matcher.count, 1)
        let match = try XCTUnwrap(matcher.match(characters: Array("pr42 ")))
        XCTAssertEqual(match.captures, ["num": "42"])

        // Opting out of group affixes strips the "pr" prefix, so "{num:digits}" lacks the 2-char prefix.
        let optedOut = SnippetTriggerAuthoringEvaluator.evaluate(
            rawTrigger: "{num:digits}",
            isCaseSensitive: false,
            requireWordBoundary: true,
            excludingID: nil,
            groupID: prGroup.id,
            ignoreGroupAffixes: true,
            groups: [prGroup],
            detectionEnabled: true
        )
        XCTAssertEqual(optedOut.effectiveTrigger, "{num:digits}")
        XCTAssertFalse(optedOut.isParameterizedTrigger)
        XCTAssertEqual(optedOut.validation, .invalidParameterizedTrigger(.missingPrefix))

        // Regex triggers remain mutually exclusive with parameterized triggers and never compose affixes.
        let regexEval = SnippetTriggerAuthoringEvaluator.evaluate(
            rawTrigger: "\\d{2}",
            isCaseSensitive: false,
            requireWordBoundary: true,
            isRegexTrigger: true,
            excludingID: nil,
            groupID: prGroup.id,
            ignoreGroupAffixes: false,
            groups: [prGroup],
            detectionEnabled: true
        )
        XCTAssertEqual(regexEval.effectiveTrigger, "\\d{2}")
        XCTAssertFalse(regexEval.isParameterizedTrigger)
        XCTAssertEqual(regexEval.validation, .valid)
    }

    func testNewEditorSafetyCopyExistsInEveryLanguage() {
        let keys = [
            "editor.image.removeConfirm.title",
            "editor.image.removeConfirm.message",
            "editor.image.removeConfirm.confirm",
            "editor.secret.removeImage.title",
            "editor.secret.removeImage.message",
            "editor.secret.removeImage.confirm",
            "editor.error.conflict.duplicate",
            "editor.error.conflict.caseShadow",
            "editor.error.conflict.prefixShadow",
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(table[key], "\(language.rawValue) is missing \(key)")
            }
        }
    }

    func testEditorPersistenceRebasesOntoLatestLibraryAndConditionalRollbackPreservesNewerWork() {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeEditorAtomic-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SnippetStore(
            location: .init(
                fileURL: directory.appendingPathComponent("snippets.json"),
                expectsExistingLibrary: false
            ),
            watcherFactory: { _ in nil },
            secretPurgeEnabled: false
        )

        let original = snippet()
        let group = SnippetGroup(name: "General", snippets: [original])
        XCTAssertEqual(store.saveGroups([group]), .saved)

        // The sheet rendered this model before another surface added a snippet.
        let renderedExisting = original
        var concurrent = store.loadGroups()
        concurrent[0].snippets.append(SnippetModel(
            title: "Concurrent",
            triggerKeyword: ":concurrent",
            replacementText: "keep"
        ))
        XCTAssertEqual(store.saveGroups(concurrent), .saved)

        var edited = original
        edited.title = "Edited"
        var finalizedBefore: [SnippetGroup]?
        var finalizedAfter: [SnippetGroup]?
        let receipt = SnippetEditorPersistenceReceipt.mutating(
            store: store,
            mutation: { latest in
                guard latest.flatMap(\.snippets).first(where: { $0.id == original.id }) == renderedExisting,
                      let after = SnippetLibraryEdit.applying(
                        snippet: edited,
                        existingID: original.id,
                        chosenGroupID: group.id,
                        fallbackGroupID: group.id,
                        to: latest
                      ) else { return false }
                latest = after
                return true
            },
            finalize: { before, after in
                finalizedBefore = before
                finalizedAfter = after
            }
        )

        XCTAssertEqual(receipt.outcome, .saved)
        receipt.finalize()
        XCTAssertEqual(finalizedBefore, concurrent)
        XCTAssertEqual(finalizedAfter, store.loadGroups())
        XCTAssertEqual(
            store.loadGroups().flatMap(\.snippets).first(where: { $0.id == original.id })?.title,
            "Edited"
        )
        XCTAssertNotNil(
            store.loadGroups().flatMap(\.snippets).first(where: {
                $0.triggerKeyword == ":concurrent"
            })
        )

        var newer = store.loadGroups()
        newer[0].snippets.append(SnippetModel(
            title: "Newer",
            triggerKeyword: ":newer",
            replacementText: "preserve"
        ))
        XCTAssertEqual(store.saveGroups(newer), .saved)
        XCTAssertEqual(receipt.rollback(), .blockedByRemoteChange)
        XCTAssertEqual(store.loadGroups(), newer)
    }

    func testSecretCreationAndRotationPushSyncAfterSecretTransactionExits() {
        let resources = Resources()
        var inSecretTransaction = false
        var access = resources.access()
        access.performSecretTransaction = { body in
            inSecretTransaction = true
            resources.events.append("secret.tx.begin")
            body()
            inSecretTransaction = false
            resources.events.append("secret.tx.end")
            return true
        }
        access.pushSecretSyncIfUnlocked = {
            XCTAssertFalse(
                inSecretTransaction,
                "SecretSyncVault push must run outside performSecretTransaction."
            )
            resources.events.append("sync.push")
        }

        let transaction = SnippetEditTransaction(resources: access)
        let secretID = UUID()
        let created = snippet(id: secretID, isSecret: true, replacement: "")
        let createOutcome = transaction.save(
            snippet: created,
            existing: nil,
            pickedImageURL: nil,
            secretIntent: .set("value-v1"),
            groupID: nil,
            persist: receipt(resources)
        )
        XCTAssertEqual(createOutcome, .committed)
        XCTAssertEqual(resources.events.suffix(3), ["library.finalize", "secret.tx.end", "sync.push"])

        resources.events.removeAll()
        let rotateOutcome = transaction.save(
            snippet: created,
            existing: created,
            pickedImageURL: nil,
            secretIntent: .set("value-v2"),
            groupID: nil,
            persist: receipt(resources)
        )
        XCTAssertEqual(rotateOutcome, .committed)
        XCTAssertEqual(resources.events.suffix(3), ["library.finalize", "secret.tx.end", "sync.push"])
    }

    func testSecretRemovalRecordsTombstoneAndPushesOnlyOnCommittedCleanup() {
        let resources = Resources()
        let secretID = UUID()
        resources.secrets[secretID] = "secret-value"
        var recordedDeletions: [UUID] = []
        var pushCount = 0
        var inSecretTransaction = false

        var access = resources.access()
        access.performSecretTransaction = { body in
            inSecretTransaction = true
            body()
            inSecretTransaction = false
            return true
        }
        access.recordSecretDeletion = { id in
            recordedDeletions.append(id)
            resources.events.append("sync.tombstone")
        }
        access.pushSecretSyncIfUnlocked = {
            XCTAssertFalse(inSecretTransaction)
            pushCount += 1
            resources.events.append("sync.push")
        }

        // Failed secret removal rolls back and must neither record a tombstone nor push.
        resources.failSecretRemove = true
        let failingTransaction = SnippetEditTransaction(resources: access)
        let existingSecret = snippet(id: secretID, isSecret: true, replacement: "")
        let downgraded = snippet(id: secretID, isSecret: false, replacement: "plain")
        let failedOutcome = failingTransaction.save(
            snippet: downgraded,
            existing: existingSecret,
            pickedImageURL: nil,
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources)
        )
        XCTAssertEqual(failedOutcome, .failed(.commitCleanup))
        XCTAssertTrue(recordedDeletions.isEmpty)
        XCTAssertEqual(pushCount, 0)

        // Committed removal records the deletion tombstone and pushes after the lock exits.
        resources.failSecretRemove = false
        resources.events.removeAll()
        let succeedingTransaction = SnippetEditTransaction(resources: access)
        let committedOutcome = succeedingTransaction.save(
            snippet: downgraded,
            existing: existingSecret,
            pickedImageURL: nil,
            secretIntent: .remove,
            groupID: nil,
            persist: receipt(resources)
        )
        XCTAssertEqual(committedOutcome, .committed)
        XCTAssertEqual(recordedDeletions, [secretID])
        XCTAssertEqual(pushCount, 1)
        XCTAssertEqual(
            resources.events.suffix(3),
            ["sync.tombstone", "library.finalize", "sync.push"]
        )
    }
}
