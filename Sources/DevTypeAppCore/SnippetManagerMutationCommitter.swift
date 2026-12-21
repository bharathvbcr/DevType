import AppKit
import Carbon.HIToolbox
import ExpanderEngine

/// Commits one manager mutation without letting an optimistic UI state outrun durable storage.
///
/// The manager owns whole-library model changes, while the snippet editor owns staged Keychain
/// and attachment edits. Duplication is the one manager action that stages a new attachment before
/// persistence, so refused or no-op writes must compensate it. Attachments removed by a committed
/// edit are deliberately retained on disk for backup recovery and collected later by backup-aware
/// deferred garbage collection (`LibraryBackupStore.prune` / `SnippetStore.collectOrphanedImages`).
/// A model-only undo is offered only when the UUID-to-resource mapping is identical before and
/// after; otherwise undo could recreate a secret without its Keychain value.
enum SnippetManagerMutationCommitter {
    enum Outcome: Equatable {
        case unchanged(cleanupFailures: Int)
        case committed(allowsModelOnlyUndo: Bool, cleanupFailures: Int)
        case stale(cleanupFailures: Int)
        case refused(SnippetStore.SaveOutcome, cleanupFailures: Int)
    }

    private struct ResourceIdentity: Equatable {
        let id: UUID
        let isSecret: Bool
        let imagePath: String
        let rtfdPath: String
    }

    static func finish(
        _ result: SnippetStore.GroupMutationResult,
        stagedImagePaths: [String] = [],
        stagedRTFDPaths: [String] = [],
        deleteImage: (String) -> Bool,
        deleteRTFD: (String) -> Bool = { _ in true }
    ) -> Outcome {
        switch result {
        case .unchanged:
            let failures = cleanup(stagedImagePaths, using: deleteImage)
                + cleanup(stagedRTFDPaths, using: deleteRTFD)
            return .unchanged(cleanupFailures: failures)
        case .rejected:
            let failures = cleanup(stagedImagePaths, using: deleteImage)
                + cleanup(stagedRTFDPaths, using: deleteRTFD)
            return .stale(cleanupFailures: failures)
        case .refused(let outcome):
            let failures = cleanup(stagedImagePaths, using: deleteImage)
                + cleanup(stagedRTFDPaths, using: deleteRTFD)
            return .refused(
                outcome,
                cleanupFailures: failures
            )
        case .saved(let before, let after):
            return .committed(
                allowsModelOnlyUndo: resourceProjection(in: before) == resourceProjection(in: after),
                cleanupFailures: 0
            )
        }
    }

    private static func resourceProjection(in groups: [SnippetGroup]) -> [ResourceIdentity] {
        groups.flatMap(\.snippets).compactMap { snippet in
            guard snippet.isSecret || !snippet.imagePath.isEmpty || !snippet.rtfdPath.isEmpty else { return nil }
            return ResourceIdentity(
                id: snippet.id,
                isSecret: snippet.isSecret,
                imagePath: snippet.imagePath,
                rtfdPath: snippet.rtfdPath
            )
        }.sorted { left, right in
            if left.id != right.id { return left.id.uuidString < right.id.uuidString }
            if left.isSecret != right.isSecret { return !left.isSecret && right.isSecret }
            if left.imagePath != right.imagePath { return left.imagePath < right.imagePath }
            return left.rtfdPath < right.rtfdPath
        }
    }

    private static func cleanup(_ paths: [String], using deleteImage: (String) -> Bool) -> Int {
        paths.reduce(into: 0) { failures, path in
            if !deleteImage(path) { failures += 1 }
        }
    }
}
