import AppKit
import ExpanderEngine

final class BulkFindReplaceKeyablePanel: FormKeyablePanel {
    override var canBecomeMain: Bool { false }
}

/// Target scope for bulk find and replace across snippets.
enum BulkFindReplaceScope: Int, CaseIterable, Equatable {
    case selectedSnippets = 0
    case currentGroup = 1
    case allSnippets = 2
}

/// Snapshot of snippets available to each scope when opening `BulkFindReplaceSheet`.
struct BulkFindReplaceScopeInput {
    let selectedSnippets: [SnippetModel]
    let currentGroupSnippets: [SnippetModel]
    let allSnippets: [SnippetModel]
    let currentGroupName: String?
    let defaultScope: BulkFindReplaceScope

    var hasSelectedSnippets: Bool { !selectedSnippets.isEmpty }
    var hasCurrentGroup: Bool { currentGroupName != nil }

    func snippets(for scope: BulkFindReplaceScope) -> [SnippetModel] {
        switch scope {
        case .selectedSnippets:
            return selectedSnippets
        case .currentGroup:
            return currentGroupSnippets
        case .allSnippets:
            return allSnippets
        }
    }

    func resolvedDefaultScope() -> BulkFindReplaceScope {
        switch defaultScope {
        case .selectedSnippets where hasSelectedSnippets:
            return .selectedSnippets
        case .currentGroup where hasCurrentGroup:
            return .currentGroup
        case .allSnippets:
            return .allSnippets
        default:
            if hasSelectedSnippets { return .selectedSnippets }
            if hasCurrentGroup { return .currentGroup }
            return .allSnippets
        }
    }
}

/// Injectable `.rtfd` document operations defaulting to `RichTextDocumentStore.shared`.
struct BulkFindReplaceRTFDAccess {
    var isPackageEvicted: (String) -> Bool
    var loadAttributedString: (String) -> NSAttributedString?
    var prefetchPackages: (Set<String>) -> Void
    var saveAttributedString: (NSAttributedString) throws -> String
    var deletePackage: (String) -> Bool

    static func live(store: RichTextDocumentStore = .shared) -> Self {
        BulkFindReplaceRTFDAccess(
            isPackageEvicted: { path in
                store.isPackageEvicted(path: path)
            },
            loadAttributedString: { path in
                store.loadAttributedString(path: path)
            },
            prefetchPackages: { paths in
                store.prefetchPackages(for: paths)
            },
            saveAttributedString: { attributed in
                try store.save(attributedString: attributed)
            },
            deletePackage: { path in
                store.deletePackage(path: path)
                return !store.packageExists(path: path)
            }
        )
    }
}

/// Asynchronous scan state for one `.rtfd` package during sheet preview.
enum BulkFindReplaceRTFDDocumentState {
    case loading
    case loaded(NSAttributedString)
    case evicted
    case unreadable
}

/// Reasons a snippet is skipped during bulk find and replace.
enum BulkFindReplaceSkipReason: Equatable {
    case secret
    case image
    case aiTransform
    case evictedRTFD
    case unreadableRTFD
}

/// Per-snippet preview state rendered in `BulkFindReplaceSheet`.
enum BulkFindReplacePreviewState: Equatable {
    case matched(matchCount: Int, beforeExcerpt: String, afterExcerpt: String, isRTFD: Bool)
    case unchanged
    case loadingRTFD
    case skipped(BulkFindReplaceSkipReason)
}

/// One row in the live preview list for `BulkFindReplaceSheet`.
struct BulkFindReplacePreviewRow: Equatable {
    let snippetID: UUID
    let title: String
    let isRTFD: Bool
    let state: BulkFindReplacePreviewState
}

/// Confirmed batch returned by `BulkFindReplaceSheet` on Apply.
struct BulkFindReplaceConfirmedBatch: Equatable {
    let query: RTFDBulkReplacer.Query
    let scope: BulkFindReplaceScope
    let targetSnippets: [SnippetModel]
    let includesRTFD: Bool
}

/// Pure planning model for bulk find and replace across plain-text, Markdown, and `.rtfd` snippets.
struct BulkFindReplacePlan: Equatable {
    let rows: [BulkFindReplacePreviewRow]
    let matchedSnippets: [SnippetModel]
    let matchedCount: Int
    let totalReplacements: Int
    let matchedRTFDCount: Int
    let skippedCount: Int
    let evictedRTFDCount: Int
    let loadingRTFDCount: Int
    let regexError: String?
    let canApply: Bool

    static func make(
        snippets: [SnippetModel],
        query: RTFDBulkReplacer.Query,
        rtfdStates: [String: BulkFindReplaceRTFDDocumentState],
        includeUnchangedRows: Bool = true
    ) -> BulkFindReplacePlan {
        var regexError: String?
        if !query.find.isEmpty && query.useRegex {
            do {
                try RTFDBulkReplacer.validate(query: query)
            } catch {
                regexError = error.localizedDescription
            }
        }

        var rows: [BulkFindReplacePreviewRow] = []
        rows.reserveCapacity(snippets.count)
        var matchedSnippets: [SnippetModel] = []
        var matchedCount = 0
        var totalReplacements = 0
        var matchedRTFDCount = 0
        var skippedCount = 0
        var evictedRTFDCount = 0
        var loadingRTFDCount = 0

        for snippet in snippets {
            if snippet.isSecret {
                skippedCount += 1
                rows.append(BulkFindReplacePreviewRow(
                    snippetID: snippet.id,
                    title: snippet.displayTitle,
                    isRTFD: false,
                    state: .skipped(.secret)
                ))
                continue
            }
            if snippet.isImageSnippet {
                skippedCount += 1
                rows.append(BulkFindReplacePreviewRow(
                    snippetID: snippet.id,
                    title: snippet.displayTitle,
                    isRTFD: false,
                    state: .skipped(.image)
                ))
                continue
            }
            if snippet.isAITransformSnippet {
                skippedCount += 1
                rows.append(BulkFindReplacePreviewRow(
                    snippetID: snippet.id,
                    title: snippet.displayTitle,
                    isRTFD: false,
                    state: .skipped(.aiTransform)
                ))
                continue
            }

            if snippet.declaresRichTextDocument {
                if snippet.rtfdPath.isEmpty {
                    skippedCount += 1
                    rows.append(BulkFindReplacePreviewRow(
                        snippetID: snippet.id,
                        title: snippet.displayTitle,
                        isRTFD: true,
                        state: .skipped(.unreadableRTFD)
                    ))
                    continue
                }
                let docState = rtfdStates[snippet.rtfdPath] ?? .loading
                switch docState {
                case .loading:
                    loadingRTFDCount += 1
                    rows.append(BulkFindReplacePreviewRow(
                        snippetID: snippet.id,
                        title: snippet.displayTitle,
                        isRTFD: true,
                        state: .loadingRTFD
                    ))

                case .evicted:
                    skippedCount += 1
                    evictedRTFDCount += 1
                    rows.append(BulkFindReplacePreviewRow(
                        snippetID: snippet.id,
                        title: snippet.displayTitle,
                        isRTFD: true,
                        state: .skipped(.evictedRTFD)
                    ))

                case .unreadable:
                    skippedCount += 1
                    rows.append(BulkFindReplacePreviewRow(
                        snippetID: snippet.id,
                        title: snippet.displayTitle,
                        isRTFD: true,
                        state: .skipped(.unreadableRTFD)
                    ))

                case .loaded(let attributed):
                    if regexError != nil || query.find.isEmpty {
                        rows.append(BulkFindReplacePreviewRow(
                            snippetID: snippet.id,
                            title: snippet.displayTitle,
                            isRTFD: true,
                            state: .unchanged
                        ))
                    } else if let result = try? RTFDBulkReplacer.replace(in: attributed, query: query),
                              result.changed {
                        matchedCount += 1
                        matchedRTFDCount += 1
                        totalReplacements += result.matchCount
                        matchedSnippets.append(snippet)
                        let beforeText = RTFDRichTextCompiler.plainTextFallback(from: attributed)
                        rows.append(BulkFindReplacePreviewRow(
                            snippetID: snippet.id,
                            title: snippet.displayTitle,
                            isRTFD: true,
                            state: .matched(
                                matchCount: result.matchCount,
                                beforeExcerpt: compactExcerpt(beforeText, around: result.firstChangeBeforeRange),
                                afterExcerpt: compactExcerpt(result.plainTextFallback, around: result.firstChangeAfterRange),
                                isRTFD: true
                            )
                        ))
                    } else {
                        rows.append(BulkFindReplacePreviewRow(
                            snippetID: snippet.id,
                            title: snippet.displayTitle,
                            isRTFD: true,
                            state: .unchanged
                        ))
                    }
                }
                continue
            }

            // Plain-text and Markdown snippets
            if regexError != nil || query.find.isEmpty {
                rows.append(BulkFindReplacePreviewRow(
                    snippetID: snippet.id,
                    title: snippet.displayTitle,
                    isRTFD: false,
                    state: .unchanged
                ))
            } else if let result = try? RTFDBulkReplacer.replace(in: snippet.replacementText, query: query),
                      result.changed {
                matchedCount += 1
                totalReplacements += result.matchCount
                matchedSnippets.append(snippet)
                rows.append(BulkFindReplacePreviewRow(
                    snippetID: snippet.id,
                    title: snippet.displayTitle,
                    isRTFD: false,
                    state: .matched(
                        matchCount: result.matchCount,
                        beforeExcerpt: compactExcerpt(snippet.replacementText, around: result.firstChangeBeforeRange),
                        afterExcerpt: compactExcerpt(result.text, around: result.firstChangeAfterRange),
                        isRTFD: false
                    )
                ))
            } else {
                rows.append(BulkFindReplacePreviewRow(
                    snippetID: snippet.id,
                    title: snippet.displayTitle,
                    isRTFD: false,
                    state: .unchanged
                ))
            }
        }

        let visibleRows = includeUnchangedRows
            ? rows
            : rows.filter { $0.state != .unchanged }
        let sortedRows = visibleRows
            .enumerated()
            .sorted { lhs, rhs in
                let lhsPriority = rowSortPriority(lhs.element.state)
                let rhsPriority = rowSortPriority(rhs.element.state)
                if lhsPriority != rhsPriority {
                    return lhsPriority < rhsPriority
                }
                return lhs.offset < rhs.offset
            }
            .map(\.element)

        let canApply = regexError == nil && !query.find.isEmpty && matchedCount > 0 && loadingRTFDCount == 0
        return BulkFindReplacePlan(
            rows: sortedRows,
            matchedSnippets: matchedSnippets,
            matchedCount: matchedCount,
            totalReplacements: totalReplacements,
            matchedRTFDCount: matchedRTFDCount,
            skippedCount: skippedCount,
            evictedRTFDCount: evictedRTFDCount,
            loadingRTFDCount: loadingRTFDCount,
            regexError: regexError,
            canApply: canApply
        )
    }

    private static func rowSortPriority(_ state: BulkFindReplacePreviewState) -> Int {
        switch state {
        case .matched:
            return 0
        case .loadingRTFD:
            return 1
        case .skipped:
            return 2
        case .unchanged:
            return 3
        }
    }

    private static func normalizeExcerptWhitespace(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func compactExcerpt(
        _ raw: String,
        around focusRange: NSRange? = nil,
        limit: Int = 48
    ) -> String {
        guard limit > 0 else { return "" }
        let normalizedFull = normalizeExcerptWhitespace(raw)
        guard normalizedFull.count > limit else { return normalizedFull }
        guard let focusRange else {
            return String(normalizedFull.prefix(limit)) + "…"
        }

        let nsRaw = raw as NSString
        let totalLength = nsRaw.length
        guard totalLength > 0 else { return "" }

        let focusStart = min(max(focusRange.location, 0), totalLength)
        let focusEnd = min(max(focusRange.location + focusRange.length, focusStart), totalLength)
        let focusLength = focusEnd - focusStart

        var windowStart: Int
        var windowEnd: Int
        if focusLength >= limit {
            windowStart = focusStart
            windowEnd = min(totalLength, focusStart + limit)
        } else {
            let remaining = limit - focusLength
            let leadingContext = remaining / 2
            let trailingContext = remaining - leadingContext
            let candidateStart = focusStart - leadingContext
            let candidateEnd = focusEnd + trailingContext

            if candidateStart < 0 {
                windowStart = 0
                windowEnd = min(totalLength, limit)
            } else if candidateEnd > totalLength {
                windowEnd = totalLength
                windowStart = max(0, totalLength - limit)
            } else {
                windowStart = candidateStart
                windowEnd = candidateEnd
            }
        }

        if windowStart > 0 && windowStart < totalLength {
            windowStart = nsRaw.rangeOfComposedCharacterSequence(at: windowStart).location
        }
        if windowEnd > 0 && windowEnd < totalLength {
            let composed = nsRaw.rangeOfComposedCharacterSequence(at: windowEnd)
            if composed.location < windowEnd {
                windowEnd = min(totalLength, NSMaxRange(composed))
            }
        }
        if windowEnd < windowStart {
            windowEnd = windowStart
        }

        let slice = nsRaw.substring(with: NSRange(location: windowStart, length: windowEnd - windowStart))
        let normalizedSlice = normalizeExcerptWhitespace(slice)
        let leadingEllipsis = windowStart > 0 ? "…" : ""
        let trailingEllipsis = windowEnd < totalLength ? "…" : ""
        return "\(leadingEllipsis)\(normalizedSlice)\(trailingEllipsis)"
    }
}

// MARK: - Off-Main Staging, Commit & Rollback Executor

/// Executes a confirmed bulk find-and-replace batch off the main thread on `store.mutationQueue`:
/// 1. Validates target snippets against the latest library snapshot outside `rmwLock`.
/// 2. Stages rewritten `.rtfd` packages via `RichTextDocumentStore.save(attributedString:)`.
/// 3. Re-validates targets and commits all plain-text, Markdown, and `.rtfd` changes inside
///    `store.mutateGroups`.
/// 4. Retains superseded `.rtfd` packages after commit for rolling backups, and deletes every
///    newly staged `.rtfd` package if staging fails or `mutateGroups` rejects, refuses, or no-ops.
enum BulkFindReplaceExecutor {
    enum StagingError: LocalizedError, Equatable {
        case evictedRTFD(String)
        case unreadableRTFD(String)

        var errorDescription: String? {
            switch self {
            case .evictedRTFD(let title):
                return "Rich-text snippet \"\(title)\" is currently stored in iCloud and not downloaded locally."
            case .unreadableRTFD(let title):
                return "Could not read rich-text snippet \"\(title)\"."
            }
        }
    }

    enum ExecutionResult {
        case completed(
            mutationResult: SnippetStore.GroupMutationResult,
            committerOutcome: SnippetManagerMutationCommitter.Outcome,
            hadStagedRTFD: Bool
        )
        case stagingFailed(error: Error, cleanupFailures: Int)
    }

    private struct StagedRTFDRewrite {
        let path: String
        let plainTextFallback: String
    }

    static func execute(
        batch: BulkFindReplaceConfirmedBatch,
        in store: SnippetStore,
        rtfdAccess: BulkFindReplaceRTFDAccess = .live(),
        now: @escaping () -> Date = Date.init,
        completion: @escaping (ExecutionResult) -> Void
    ) {
        store.mutationQueue.async {
            let outcome = runOnMutationQueue(
                batch: batch,
                in: store,
                rtfdAccess: rtfdAccess,
                now: now
            )
            DispatchQueue.main.async {
                completion(outcome)
            }
        }
    }

    /// Synchronous core executed on `store.mutationQueue`. Exposed internally for deterministic testing.
    static func runOnMutationQueue(
        batch: BulkFindReplaceConfirmedBatch,
        in store: SnippetStore,
        rtfdAccess: BulkFindReplaceRTFDAccess = .live(),
        now: () -> Date = Date.init
    ) -> ExecutionResult {
        let targetSnippets = batch.targetSnippets
        guard !targetSnippets.isEmpty else {
            return .completed(
                mutationResult: .unchanged(current: store.loadGroups()),
                committerOutcome: .unchanged(cleanupFailures: 0),
                hadStagedRTFD: false
            )
        }

        let targetIDs = Set(targetSnippets.map(\.id))
        guard targetIDs.count == targetSnippets.count else {
            let current = store.loadGroups()
            return .completed(
                mutationResult: .rejected(current: current),
                committerOutcome: .stale(cleanupFailures: 0),
                hadStagedRTFD: false
            )
        }

        let preflightGroups = store.loadGroups()
        guard allTargetsMatchLive(targetSnippets, in: preflightGroups) else {
            return .completed(
                mutationResult: .rejected(current: preflightGroups),
                committerOutcome: .stale(cleanupFailures: 0),
                hadStagedRTFD: false
            )
        }

        // Stage rewritten `.rtfd` packages outside `rmwLock`.
        var stagedBySnippetID: [UUID: StagedRTFDRewrite] = [:]
        var stagedRTFDPaths: [String] = []
        do {
            try RTFDBulkReplacer.validate(query: batch.query)
            for snippet in targetSnippets where snippet.declaresRichTextDocument {
                guard !snippet.isSecret, !snippet.isImageSnippet, !snippet.isAITransformSnippet else {
                    continue
                }
                if rtfdAccess.isPackageEvicted(snippet.rtfdPath) {
                    rtfdAccess.prefetchPackages([snippet.rtfdPath])
                    throw StagingError.evictedRTFD(snippet.displayTitle)
                }
                guard let attributed = rtfdAccess.loadAttributedString(snippet.rtfdPath) else {
                    throw StagingError.unreadableRTFD(snippet.displayTitle)
                }
                let rewritten = try RTFDBulkReplacer.replace(in: attributed, query: batch.query)
                guard rewritten.changed else { continue }
                let newPath = try rtfdAccess.saveAttributedString(rewritten.attributedString)
                stagedRTFDPaths.append(newPath)
                stagedBySnippetID[snippet.id] = StagedRTFDRewrite(
                    path: newPath,
                    plainTextFallback: rewritten.plainTextFallback
                )
            }
        } catch {
            let cleanupFailures = stagedRTFDPaths.reduce(into: 0) { failures, path in
                if !rtfdAccess.deletePackage(path) { failures += 1 }
            }
            return .stagingFailed(error: error, cleanupFailures: cleanupFailures)
        }

        let timestamp = now()
        let result = store.mutateGroups { latest in
            guard allTargetsMatchLive(targetSnippets, in: latest) else {
                return false
            }

            var changed = false
            for gi in latest.indices {
                for si in latest[gi].snippets.indices {
                    let snippet = latest[gi].snippets[si]
                    guard targetIDs.contains(snippet.id) else { continue }
                    guard !snippet.isSecret, !snippet.isImageSnippet, !snippet.isAITransformSnippet else {
                        continue
                    }

                    if snippet.declaresRichTextDocument {
                        guard let staged = stagedBySnippetID[snippet.id] else { continue }
                        latest[gi].snippets[si].rtfdPath = staged.path
                        latest[gi].snippets[si].replacementText = staged.plainTextFallback
                        latest[gi].snippets[si].updatedAt = timestamp
                        changed = true
                    } else if let rewritten = try? RTFDBulkReplacer.replace(
                        in: snippet.replacementText,
                        query: batch.query
                    ), rewritten.changed {
                        latest[gi].snippets[si].replacementText = rewritten.text
                        latest[gi].snippets[si].updatedAt = timestamp
                        changed = true
                    }
                }
            }
            return changed
        }

        // On `.saved`, superseded `.rtfd` packages are intentionally retained on disk so rolling
        // backups remain restorable via backup-aware orphan collection. On `.rejected`, `.refused`,
        // or `.unchanged`, every newly staged `.rtfd` package is deleted here.
        let committerOutcome = SnippetManagerMutationCommitter.finish(
            result,
            stagedImagePaths: [],
            stagedRTFDPaths: stagedRTFDPaths,
            deleteImage: { _ in true },
            deleteRTFD: rtfdAccess.deletePackage
        )
        return .completed(
            mutationResult: result,
            committerOutcome: committerOutcome,
            hadStagedRTFD: !stagedRTFDPaths.isEmpty
        )
    }

    private static func allTargetsMatchLive(
        _ expectedSnippets: [SnippetModel],
        in groups: [SnippetGroup]
    ) -> Bool {
        let liveByID = Dictionary(grouping: groups.flatMap(\.snippets), by: \.id)
        return expectedSnippets.allSatisfy { expected in
            liveByID[expected.id] == [expected]
        }
    }
}

private extension SnippetModel {
    /// Rich text by declared format, even when the package path is missing. `isRTFDFormatted`
    /// is false for a missing path, which would let a replace rewrite the plain-text fallback
    /// of a broken rich snippet as if it were ordinary text.
    var declaresRichTextDocument: Bool { effectiveContentFormat == .rtfd }
}

// MARK: - Modal Sheet Entry Point

/// Crimson Glass modal sheet for bulk find and replace across plain-text, Markdown,
/// and `.rtfd` rich-text snippets with live preview and safe skip feedback.
enum BulkFindReplaceSheet {
    static let panelSize = NSSize(width: 540, height: 540)

    private static let presenter = ModalSheetPresenter(context: "BulkFindReplace")

    static var isOpen: Bool { presenter.isOpen }

    static func present(
        from hostWindow: NSWindow?,
        scopeInput: BulkFindReplaceScopeInput,
        rtfdAccess: BulkFindReplaceRTFDAccess = .live(),
        loc: LocalizationManager = .shared,
        completion: @escaping (BulkFindReplaceConfirmedBatch?) -> Void
    ) {
        FormModalSheetScaffold.present(
            presenter: presenter,
            panelSize: panelSize,
            from: hostWindow,
            loc: loc,
            makePanel: { rect in
                let panel = BulkFindReplaceKeyablePanel(
                    contentRect: rect,
                    styleMask: [.borderless],
                    backing: .buffered,
                    defer: false
                )
                let panelTitle = loc.s("manager.bulk.findReplace.title")
                panel.title = panelTitle
                panel.setAccessibilityTitle(panelTitle)
                panel.setAccessibilityLabel(panelTitle)
                return panel
            },
            makeController: { onFinish in
                BulkFindReplaceController(
                    scopeInput: scopeInput,
                    rtfdAccess: rtfdAccess,
                    loc: loc,
                    onFinish: onFinish
                )
            },
            onSubmit: { $0.submitFromKeyboard() },
            onCancel: { $0.cancelFromKeyboard() },
            configureKeyViewLoop: { controller, panel in
                controller.rebuildKeyViewLoop(in: panel)
            },
            initialFocus: { $0.focusFindField() },
            teardown: { controller in
                controller.stopMaterializationObserver()
                controller.footerNoticeStack.resetAnnouncementState()
                controller.announcementCoordinator.reset()
            },
            completion: completion
        )
    }

    static func dismiss() {
        presenter.dismiss()
    }
}

// MARK: - Preview row cell

private final class BulkFindReplacePreviewCellView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("BulkFindReplacePreviewCell")

    private let titleLabel = DevTypeTheme.makeLabel(
        "",
        style: .body,
        weight: .medium,
        color: DevTypeTheme.textPrimary
    )
    private let excerptLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        weight: .regular,
        family: .monospaced,
        color: DevTypeTheme.textSecondary
    )
    private let formatBadge = PillBadgeView(
        text: "",
        tint: DevTypeTheme.statusBlue,
        style: .caption2,
        weight: .semibold,
        truncates: true
    )
    private let matchBadge = PillBadgeView(
        text: "",
        tint: DevTypeTheme.accentBright,
        style: .caption2,
        weight: .semibold,
        truncates: true
    )
    private let statusLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        weight: .regular,
        color: DevTypeTheme.textTertiary
    )
    private let trailingStack = NSStackView()
    private let separator = DevTypeTheme.makeHairline()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        excerptLabel.translatesAutoresizingMaskIntoConstraints = false
        excerptLabel.lineBreakMode = .byTruncatingTail
        excerptLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        formatBadge.maximumWidth = 72
        matchBadge.maximumWidth = 120

        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentHuggingPriority(.defaultHigh, for: .horizontal)

        let textStack = NSStackView(views: [titleLabel, excerptLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 2
        textStack.translatesAutoresizingMaskIntoConstraints = false

        trailingStack.orientation = .horizontal
        trailingStack.alignment = .centerY
        trailingStack.spacing = 6
        trailingStack.translatesAutoresizingMaskIntoConstraints = false
        trailingStack.addArrangedSubview(formatBadge)
        trailingStack.addArrangedSubview(matchBadge)
        trailingStack.addArrangedSubview(statusLabel)

        addSubview(textStack)
        addSubview(trailingStack)
        addSubview(separator)

        NSLayoutConstraint.activate([
            textStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingStack.leadingAnchor, constant: -10),

            trailingStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            trailingStack.centerYAnchor.constraint(equalTo: centerYAnchor),

            separator.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(row: BulkFindReplacePreviewRow, showSeparator: Bool, loc: LocalizationManager) {
        titleLabel.stringValue = row.title
        separator.isHidden = !showSeparator

        if row.isRTFD {
            formatBadge.update(text: loc.s("manager.bulk.findReplace.badge.rtfd"), tint: DevTypeTheme.statusBlue)
            formatBadge.isHidden = false
        } else {
            formatBadge.isHidden = true
        }

        let accessibilitySummary: String
        switch row.state {
        case .matched(let matchCount, let beforeExcerpt, let afterExcerpt, _):
            titleLabel.textColor = DevTypeTheme.textPrimary
            excerptLabel.stringValue = "\(beforeExcerpt) → \(afterExcerpt)"
            excerptLabel.isHidden = false
            let matchText = loc.p("manager.bulk.findReplace.matchBadge", count: matchCount, matchCount)
            matchBadge.update(text: matchText, tint: DevTypeTheme.accentBright)
            matchBadge.isHidden = false
            statusLabel.isHidden = true
            accessibilitySummary = "\(row.title): \(matchText), \(beforeExcerpt) → \(afterExcerpt)"

        case .unchanged:
            titleLabel.textColor = DevTypeTheme.textSecondary
            excerptLabel.isHidden = true
            matchBadge.isHidden = true
            statusLabel.textColor = DevTypeTheme.textTertiary
            statusLabel.stringValue = loc.s("manager.bulk.findReplace.unchanged")
            statusLabel.isHidden = false
            accessibilitySummary = "\(row.title): \(statusLabel.stringValue)"

        case .loadingRTFD:
            titleLabel.textColor = DevTypeTheme.textSecondary
            excerptLabel.isHidden = true
            matchBadge.isHidden = true
            statusLabel.textColor = DevTypeTheme.statusBlue
            statusLabel.stringValue = loc.s("manager.bulk.findReplace.loadingRTFD")
            statusLabel.isHidden = false
            accessibilitySummary = "\(row.title): \(statusLabel.stringValue)"

        case .skipped(let reason):
            titleLabel.textColor = DevTypeTheme.textSecondary
            excerptLabel.isHidden = true
            matchBadge.isHidden = true
            let reasonText: String
            switch reason {
            case .secret:
                statusLabel.textColor = DevTypeTheme.textTertiary
                reasonText = loc.s("manager.bulk.findReplace.skip.secret")
            case .image:
                statusLabel.textColor = DevTypeTheme.textTertiary
                reasonText = loc.s("manager.bulk.findReplace.skip.image")
            case .aiTransform:
                statusLabel.textColor = DevTypeTheme.textTertiary
                reasonText = loc.s("manager.bulk.findReplace.skip.aiTransform")
            case .evictedRTFD:
                statusLabel.textColor = DevTypeTheme.statusOrange
                reasonText = loc.s("manager.bulk.findReplace.skip.evictedRTFD")
            case .unreadableRTFD:
                statusLabel.textColor = DevTypeTheme.statusOrange
                reasonText = loc.s("manager.bulk.findReplace.skip.unreadableRTFD")
            }
            statusLabel.stringValue = reasonText
            statusLabel.isHidden = false
            accessibilitySummary = "\(row.title): \(reasonText)"
        }

        dtApplyRowAccessibility(
            RowAccessibilityDescriptor(role: .row, label: accessibilitySummary),
            visibleBadges: [formatBadge]
        )
    }
}

// MARK: - Controller

final class BulkFindReplaceController:
    AccessiblePanelController,
    NSTextFieldDelegate,
    NSTableViewDataSource,
    NSTableViewDelegate,
    ModalSheetDirtyStateChecking {
    private let scopeInput: BulkFindReplaceScopeInput
    private let rtfdAccess: BulkFindReplaceRTFDAccess
    private let loc: LocalizationManager
    private let onFinish: (BulkFindReplaceConfirmedBatch?) -> Void
    private let scanQueue = DispatchQueue(label: "devtype.bulkFindReplace.rtfdScan", qos: .userInitiated)

    let scopeControl: NSSegmentedControl
    let findField = GlassTextField()
    let replaceField = GlassTextField()
    let caseSensitiveCheckbox: NSButton
    let regexCheckbox: NSButton
    let showUnchangedCheckbox: NSButton
    let previewSummaryLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        weight: .medium,
        color: DevTypeTheme.textSecondary
    )
    let previewTableView: NSTableView
    let previewWellView: ThemeReactiveTableWellView
    let footerNoticeLabel: NSTextField
    let rtfdUndoWarningLabel: NSTextField
    let footerNoticeStack: AccessibleFooterNoticeStack
    let cancelButton: CapsuleButton
    let applyButton: CapsuleButton

    private(set) var scaffold: FormModalSheetScaffold?
    private(set) var activeScope: BulkFindReplaceScope
    private(set) var currentPlan: BulkFindReplacePlan
    private var rtfdCache: [String: BulkFindReplaceRTFDDocumentState] = [:]
    private var scanGeneration: UInt64 = 0
    private var materializationObserver: NSObjectProtocol?

    var hasUnsavedChanges: Bool {
        !findField.stringValue.isEmpty || !replaceField.stringValue.isEmpty
    }

    override var keyViewLoopSections: [[NSView]] {
        [
            [scopeControl],
            [findField, replaceField],
            [caseSensitiveCheckbox, regexCheckbox, showUnchangedCheckbox],
            [previewTableView],
            [cancelButton, applyButton]
        ]
    }

    override var preferredInitialFocusView: NSView? {
        findField
    }

    init(
        scopeInput: BulkFindReplaceScopeInput,
        rtfdAccess: BulkFindReplaceRTFDAccess = .live(),
        loc: LocalizationManager = .shared,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        onFinish: @escaping (BulkFindReplaceConfirmedBatch?) -> Void
    ) {
        self.scopeInput = scopeInput
        self.rtfdAccess = rtfdAccess
        self.loc = loc
        self.onFinish = onFinish
        let resolvedScope = scopeInput.resolvedDefaultScope()
        self.activeScope = resolvedScope

        let groupSegmentTitle: String
        if let groupName = scopeInput.currentGroupName, !groupName.isEmpty {
            groupSegmentTitle = loc.s("manager.bulk.findReplace.scope.groupNamed", groupName)
        } else {
            groupSegmentTitle = loc.s("manager.bulk.findReplace.scope.currentGroup")
        }

        self.scopeControl = DevTypeTheme.makeSegmentedControl(
            labels: [
                loc.s("manager.bulk.findReplace.scope.selected"),
                groupSegmentTitle,
                loc.s("manager.bulk.findReplace.scope.all")
            ],
            trackingMode: .selectOne,
            target: nil,
            action: nil,
            style: .caption2,
            weight: .medium
        )
        self.caseSensitiveCheckbox = DevTypeTheme.makeButton(
            checkboxWithTitle: loc.s("manager.bulk.findReplace.caseSensitive"),
            target: nil,
            action: nil,
            style: .body
        )
        self.regexCheckbox = DevTypeTheme.makeButton(
            checkboxWithTitle: loc.s("manager.bulk.findReplace.useRegex"),
            target: nil,
            action: nil,
            style: .body
        )
        self.showUnchangedCheckbox = DevTypeTheme.makeButton(
            checkboxWithTitle: loc.s("manager.bulk.findReplace.showUnchanged"),
            target: nil,
            action: nil,
            style: .body
        )
        let tableView = NSTableView()
        self.previewTableView = tableView
        self.previewWellView = ThemeReactiveTableWellView(tableView: tableView)
        let noticeLabel = DevTypeTheme.makeLabel(
            "",
            style: .caption2,
            weight: .medium,
            color: DevTypeTheme.statusOrange,
            wrapping: true
        )
        let undoWarningLabel = DevTypeTheme.makeLabel(
            "",
            style: .caption2,
            weight: .medium,
            color: DevTypeTheme.statusOrange,
            wrapping: true
        )
        self.footerNoticeLabel = noticeLabel
        self.rtfdUndoWarningLabel = undoWarningLabel
        self.footerNoticeStack = AccessibleFooterNoticeStack(
            labels: [noticeLabel, undoWarningLabel],
            announcementCoordinator: announcementCoordinator
        )
        self.cancelButton = CapsuleButton(title: loc.s("common.cancel"), style: .secondary)
        self.applyButton = CapsuleButton(title: loc.s("manager.bulk.findReplace.applyDisabled"), style: .primary)
        self.currentPlan = BulkFindReplacePlan.make(
            snippets: scopeInput.snippets(for: resolvedScope),
            query: RTFDBulkReplacer.Query(find: "", replace: ""),
            rtfdStates: [:]
        )
        super.init(announcementCoordinator: announcementCoordinator)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        stopMaterializationObserver()
    }

    override func loadView() {
        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)
        applyButton.target = self
        applyButton.action = #selector(applyTapped)

        footerNoticeStack.setNotice(nil, on: footerNoticeLabel)
        footerNoticeStack.setNotice(nil, on: rtfdUndoWarningLabel)

        let scaffold = FormModalSheetScaffold(
            panelSize: BulkFindReplaceSheet.panelSize,
            title: loc.s("manager.bulk.findReplace.title"),
            subtitle: loc.s("manager.bulk.findReplace.subtitle"),
            footerAccessoryView: footerNoticeStack,
            cancelButton: cancelButton,
            primaryButton: applyButton
        )
        self.scaffold = scaffold

        let form = scaffold.formContentView

        // Scope selector
        let scopeCaption = DevTypeTheme.makeFieldCaption(loc.s("manager.bulk.findReplace.scopeLabel"))
        scopeControl.translatesAutoresizingMaskIntoConstraints = false
        scopeControl.target = self
        scopeControl.action = #selector(scopeChanged)
        scopeControl.setEnabled(scopeInput.hasSelectedSnippets, forSegment: BulkFindReplaceScope.selectedSnippets.rawValue)
        scopeControl.setEnabled(scopeInput.hasCurrentGroup, forSegment: BulkFindReplaceScope.currentGroup.rawValue)
        scopeControl.setEnabled(true, forSegment: BulkFindReplaceScope.allSnippets.rawValue)
        scopeControl.selectedSegment = activeScope.rawValue
        scopeControl.setAccessibilityLabel(loc.s("manager.bulk.findReplace.ax.scope"))

        // Find & Replace inputs
        let findCaption = DevTypeTheme.makeFieldCaption(loc.s("manager.bulk.findReplace.findLabel"))
        findField.placeholderString = loc.s("manager.bulk.findReplace.findPlaceholder")
        findField.dtBindFont(style: .body, weight: .regular, family: .monospaced)
        findField.delegate = self
        findField.setAccessibilityLabel(loc.s("manager.bulk.findReplace.ax.find"))

        let replaceCaption = DevTypeTheme.makeFieldCaption(loc.s("manager.bulk.findReplace.replaceLabel"))
        replaceField.placeholderString = loc.s("manager.bulk.findReplace.replacePlaceholder")
        replaceField.dtBindFont(style: .body, weight: .regular, family: .monospaced)
        replaceField.delegate = self
        replaceField.setAccessibilityLabel(loc.s("manager.bulk.findReplace.ax.replace"))

        let findColumn = NSStackView(views: [findCaption, findField])
        findColumn.orientation = .vertical
        findColumn.alignment = .leading
        findColumn.spacing = 4
        findColumn.translatesAutoresizingMaskIntoConstraints = false

        let replaceColumn = NSStackView(views: [replaceCaption, replaceField])
        replaceColumn.orientation = .vertical
        replaceColumn.alignment = .leading
        replaceColumn.spacing = 4
        replaceColumn.translatesAutoresizingMaskIntoConstraints = false

        let fieldsRow = NSStackView(views: [findColumn, replaceColumn])
        fieldsRow.orientation = .horizontal
        fieldsRow.distribution = .fillEqually
        fieldsRow.spacing = 12
        fieldsRow.translatesAutoresizingMaskIntoConstraints = false

        // Options row
        caseSensitiveCheckbox.translatesAutoresizingMaskIntoConstraints = false
        caseSensitiveCheckbox.state = .off
        caseSensitiveCheckbox.target = self
        caseSensitiveCheckbox.action = #selector(optionToggled)

        regexCheckbox.translatesAutoresizingMaskIntoConstraints = false
        regexCheckbox.state = .off
        regexCheckbox.target = self
        regexCheckbox.action = #selector(optionToggled)

        showUnchangedCheckbox.translatesAutoresizingMaskIntoConstraints = false
        showUnchangedCheckbox.state = .off
        showUnchangedCheckbox.target = self
        showUnchangedCheckbox.action = #selector(optionToggled)

        let optionsRow = NSStackView(views: [caseSensitiveCheckbox, regexCheckbox, showUnchangedCheckbox])
        optionsRow.orientation = .horizontal
        optionsRow.alignment = .centerY
        optionsRow.spacing = 16
        optionsRow.translatesAutoresizingMaskIntoConstraints = false

        // Preview header + recessed scrollable list
        previewSummaryLabel.translatesAutoresizingMaskIntoConstraints = false

        let previewWell = previewWellView
        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        previewTableView.headerView = nil
        previewTableView.backgroundColor = .clear
        previewTableView.selectionHighlightStyle = .regular
        previewTableView.intercellSpacing = .zero
        previewTableView.dtBindRowHeight(base: 42)
        previewTableView.dataSource = self
        previewTableView.delegate = self
        previewTableView.setAccessibilityLabel(loc.s("manager.bulk.findReplace.ax.preview"))

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("preview"))
        column.resizingMask = .autoresizingMask
        previewTableView.addTableColumn(column)
        scrollView.documentView = previewTableView

        previewWell.addSubview(scrollView)

        form.addSubview(scopeCaption)
        form.addSubview(scopeControl)
        form.addSubview(fieldsRow)
        form.addSubview(optionsRow)
        form.addSubview(previewSummaryLabel)
        form.addSubview(previewWell)

        NSLayoutConstraint.activate([
            scopeCaption.topAnchor.constraint(equalTo: form.topAnchor),
            scopeCaption.leadingAnchor.constraint(equalTo: form.leadingAnchor),
            scopeCaption.trailingAnchor.constraint(equalTo: form.trailingAnchor),

            scopeControl.topAnchor.constraint(equalTo: scopeCaption.bottomAnchor, constant: 4),
            scopeControl.leadingAnchor.constraint(equalTo: form.leadingAnchor),
            scopeControl.trailingAnchor.constraint(lessThanOrEqualTo: form.trailingAnchor),

            fieldsRow.topAnchor.constraint(equalTo: scopeControl.bottomAnchor, constant: 12),
            fieldsRow.leadingAnchor.constraint(equalTo: form.leadingAnchor),
            fieldsRow.trailingAnchor.constraint(equalTo: form.trailingAnchor),
            findField.widthAnchor.constraint(equalTo: findColumn.widthAnchor),
            replaceField.widthAnchor.constraint(equalTo: replaceColumn.widthAnchor),

            optionsRow.topAnchor.constraint(equalTo: fieldsRow.bottomAnchor, constant: 10),
            optionsRow.leadingAnchor.constraint(equalTo: form.leadingAnchor),
            optionsRow.trailingAnchor.constraint(lessThanOrEqualTo: form.trailingAnchor),

            previewSummaryLabel.topAnchor.constraint(equalTo: optionsRow.bottomAnchor, constant: 12),
            previewSummaryLabel.leadingAnchor.constraint(equalTo: form.leadingAnchor),
            previewSummaryLabel.trailingAnchor.constraint(equalTo: form.trailingAnchor),

            previewWell.topAnchor.constraint(equalTo: previewSummaryLabel.bottomAnchor, constant: 6),
            previewWell.leadingAnchor.constraint(equalTo: form.leadingAnchor),
            previewWell.trailingAnchor.constraint(equalTo: form.trailingAnchor),
            previewWell.heightAnchor.constraint(greaterThanOrEqualToConstant: 168),
            previewWell.bottomAnchor.constraint(equalTo: form.bottomAnchor),

            scrollView.topAnchor.constraint(equalTo: previewWell.topAnchor, constant: 2),
            scrollView.leadingAnchor.constraint(equalTo: previewWell.leadingAnchor, constant: 2),
            scrollView.trailingAnchor.constraint(equalTo: previewWell.trailingAnchor, constant: -2),
            scrollView.bottomAnchor.constraint(equalTo: previewWell.bottomAnchor, constant: -2)
        ])

        view = scaffold.glassView
        startMaterializationObserver()
        scanRTFDForActiveScope()
        refreshPreview(announce: false)
    }

    func focusFindField() {
        rebuildKeyViewLoop()
        _ = focusInitialControl()
    }

    func stopMaterializationObserver() {
        if let observer = materializationObserver {
            NotificationCenter.default.removeObserver(observer)
            materializationObserver = nil
        }
    }

    private func startMaterializationObserver() {
        guard materializationObserver == nil else { return }
        materializationObserver = NotificationCenter.default.addObserver(
            forName: RichTextDocumentStore.didMaterializePackageNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self,
                  let path = notification.userInfo?["path"] as? String,
                  !path.isEmpty else { return }
            self.rtfdCache.removeValue(forKey: path)
            self.refreshPreview(announce: false)
            self.scanRTFDForActiveScope()
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        refreshPreview()
    }

    @objc private func scopeChanged() {
        guard let nextScope = BulkFindReplaceScope(rawValue: scopeControl.selectedSegment) else {
            return
        }
        guard nextScope != activeScope else { return }
        activeScope = nextScope
        scanRTFDForActiveScope()
        refreshPreview()
    }

    @objc private func optionToggled() {
        refreshPreview()
    }

    /// Scans any uncached `.rtfd` snippets in the active scope off the main thread.
    /// Evicted iCloud packages are marked `.evicted` and queued for background prefetching.
    func scanRTFDForActiveScope() {
        let activeSnippets = scopeInput.snippets(for: activeScope)
        let pendingPaths = Set(
            activeSnippets
                .filter { $0.isRTFDFormatted && !$0.isSecret && !$0.isImageSnippet && !$0.isAITransformSnippet }
                .map(\.rtfdPath)
                .filter { path in
                    guard !path.isEmpty else { return false }
                    if case .loaded = rtfdCache[path] { return false }
                    return true
                }
        )
        guard !pendingPaths.isEmpty else { return }

        scanGeneration &+= 1
        let generation = scanGeneration
        let access = rtfdAccess
        let sortedPaths = pendingPaths.sorted()

        scanQueue.async { [weak self] in
            var scanned: [String: BulkFindReplaceRTFDDocumentState] = [:]
            var evictedPaths: Set<String> = []

            for path in sortedPaths {
                if access.isPackageEvicted(path) {
                    scanned[path] = .evicted
                    evictedPaths.insert(path)
                    continue
                }
                if let attributed = access.loadAttributedString(path) {
                    scanned[path] = .loaded(attributed)
                } else if access.isPackageEvicted(path) {
                    scanned[path] = .evicted
                    evictedPaths.insert(path)
                } else {
                    scanned[path] = .unreadable
                }
            }

            if !evictedPaths.isEmpty {
                access.prefetchPackages(evictedPaths)
            }

            DispatchQueue.main.async {
                guard let self, self.scanGeneration == generation else { return }
                for (path, state) in scanned {
                    self.rtfdCache[path] = state
                }
                self.refreshPreview(announce: false, announceNoticeDeltas: true)
            }
        }
    }

    func currentQuery() -> RTFDBulkReplacer.Query {
        RTFDBulkReplacer.Query(
            find: findField.stringValue,
            replace: replaceField.stringValue,
            caseSensitive: caseSensitiveCheckbox.state == .on,
            useRegex: regexCheckbox.state == .on
        )
    }

    func refreshPreview(announce: Bool = true, announceNoticeDeltas: Bool? = nil) {
        let query = currentQuery()
        let plan = BulkFindReplacePlan.make(
            snippets: scopeInput.snippets(for: activeScope),
            query: query,
            rtfdStates: rtfdCache,
            includeUnchangedRows: query.find.isEmpty || showUnchangedCheckbox.state == .on
        )
        currentPlan = plan

        var activeNotices: [AccessibleFooterNoticeStack.NoticeItem] = []

        if let regexError = plan.regexError {
            previewSummaryLabel.stringValue = loc.s("manager.bulk.findReplace.invalidRegex")
            footerNoticeStack.setNotice(regexError, on: footerNoticeLabel, color: DevTypeTheme.redBright)
            activeNotices.append(.init(regexError, priority: .high))
        } else if plan.evictedRTFDCount > 0 {
            let evictedText = loc.p(
                "manager.bulk.findReplace.evictedNotice",
                count: plan.evictedRTFDCount,
                plan.evictedRTFDCount
            )
            footerNoticeStack.setNotice(evictedText, on: footerNoticeLabel, color: DevTypeTheme.statusOrange)
            activeNotices.append(.init(evictedText, priority: .high))
            updateSummaryLabel(for: plan)
        } else {
            footerNoticeStack.setNotice(nil, on: footerNoticeLabel)
            updateSummaryLabel(for: plan)
        }

        if plan.matchedRTFDCount > 0 {
            let warningText = loc.s("manager.bulk.findReplace.rtfdUndoWarning")
            footerNoticeStack.setNotice(warningText, on: rtfdUndoWarningLabel, color: DevTypeTheme.statusOrange)
            activeNotices.append(.init(warningText, priority: .high))
        } else {
            footerNoticeStack.setNotice(nil, on: rtfdUndoWarningLabel)
        }

        if plan.canApply {
            applyButton.title = loc.p(
                "manager.bulk.findReplace.apply",
                count: plan.matchedCount,
                plan.matchedCount
            )
        } else if plan.loadingRTFDCount > 0, plan.regexError == nil, !query.find.isEmpty {
            applyButton.title = loc.s("manager.bulk.findReplace.loadingRTFD")
        } else {
            applyButton.title = loc.s("manager.bulk.findReplace.applyDisabled")
        }
        setControlEnabled(applyButton, isEnabled: plan.canApply)
        previewTableView.reloadData()
        rebuildKeyViewLoop()
        let shouldAnnounceNoticeDeltas = announceNoticeDeltas ?? announce
        if announce || shouldAnnounceNoticeDeltas {
            footerNoticeStack.publishAnnouncements(
                notices: activeNotices,
                summary: previewSummaryLabel.stringValue,
                announceSummary: announce
            )
        } else {
            footerNoticeStack.recordBaseline(
                notices: activeNotices,
                summary: previewSummaryLabel.stringValue
            )
        }
    }

    private func updateSummaryLabel(for plan: BulkFindReplacePlan) {
        if plan.skippedCount > 0 {
            previewSummaryLabel.stringValue = loc.s(
                "manager.bulk.findReplace.previewSummary.withSkipped",
                plan.matchedCount,
                plan.totalReplacements,
                plan.skippedCount
            )
        } else {
            previewSummaryLabel.stringValue = loc.s(
                "manager.bulk.findReplace.previewSummary",
                plan.matchedCount,
                plan.totalReplacements
            )
        }
    }

    func cancelFromKeyboard() {
        cancelTapped()
    }

    func submitFromKeyboard() {
        guard currentPlan.canApply else { return }
        applyTapped()
    }

    @objc private func cancelTapped() {
        onFinish(nil)
    }

    @objc private func applyTapped() {
        guard currentPlan.canApply else { return }
        onFinish(BulkFindReplaceConfirmedBatch(
            query: currentQuery(),
            scope: activeScope,
            targetSnippets: currentPlan.matchedSnippets,
            includesRTFD: currentPlan.matchedRTFDCount > 0
        ))
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        currentPlan.rows.count
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        RoundedSelectionRowView.dequeue(from: tableView, owner: self)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard currentPlan.rows.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(withIdentifier: BulkFindReplacePreviewCellView.reuseIdentifier, owner: self) as? BulkFindReplacePreviewCellView)
            ?? BulkFindReplacePreviewCellView()
        cell.configure(
            row: currentPlan.rows[row],
            showSeparator: row < currentPlan.rows.count - 1,
            loc: loc
        )
        return cell
    }
}
