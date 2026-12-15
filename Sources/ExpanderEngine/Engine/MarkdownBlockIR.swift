import Foundation

/// A single styled inline text run in the pure-Swift `Sendable` Markdown IR.
public struct MarkdownInlineRun: Equatable, Hashable, Sendable {
    public let text: String
    public let isCode: Bool
    public let isStrong: Bool
    public let isEmphasized: Bool
    public let isStrikethrough: Bool
    public let link: URL?

    public init(
        text: String,
        isCode: Bool = false,
        isStrong: Bool = false,
        isEmphasized: Bool = false,
        isStrikethrough: Bool = false,
        link: URL? = nil
    ) {
        self.text = text
        self.isCode = isCode
        self.isStrong = isStrong
        self.isEmphasized = isEmphasized
        self.isStrikethrough = isStrikethrough
        self.link = link
    }
}

/// Parsed inline line in the pure-Swift `Sendable` Markdown IR.
public struct MarkdownInlineLineIR: Equatable, Hashable, Sendable {
    public let rawContent: String
    public let plainText: String
    public let runs: [MarkdownInlineRun]

    public init(rawContent: String, plainText: String, runs: [MarkdownInlineRun]) {
        self.rawContent = rawContent
        self.plainText = plainText
        self.runs = runs
    }
}

/// Ordered list item in the pure-Swift `Sendable` Markdown IR.
public struct MarkdownOrderedListItemIR: Equatable, Hashable, Sendable {
    public let number: Int
    public let line: MarkdownInlineLineIR

    public init(number: Int, line: MarkdownInlineLineIR) {
        self.number = number
        self.line = line
    }
}

/// Structural block kind in the pure-Swift `Sendable` Markdown IR.
public enum MarkdownBlockKind: Equatable, Hashable, Sendable {
    case paragraph([MarkdownInlineLineIR])
    case heading(level: Int, line: MarkdownInlineLineIR)
    case unorderedList([MarkdownInlineLineIR])
    case orderedList([MarkdownOrderedListItemIR])
    case blockquote([MarkdownInlineLineIR])
    case blankLine
}

/// Immutable, `Sendable` block intermediate representation produced off the main thread.
public struct MarkdownBlockIR: Equatable, Hashable, Sendable {
    public let kind: MarkdownBlockKind
    public let plainText: String
    public let plainUTF16Length: Int
    public let contentHash: UInt64

    public init(kind: MarkdownBlockKind) {
        self.kind = kind
        let plain = Self.computePlainText(for: kind)
        self.plainText = plain
        self.plainUTF16Length = plain.utf16.count
        self.contentHash = Self.computeContentHash(for: kind)
    }

    public static func == (lhs: MarkdownBlockIR, rhs: MarkdownBlockIR) -> Bool {
        lhs.contentHash == rhs.contentHash && lhs.kind == rhs.kind
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(contentHash)
    }

    private static func computePlainText(for kind: MarkdownBlockKind) -> String {
        switch kind {
        case .paragraph(let lines):
            return lines.map(\.plainText).joined(separator: "\n")
        case .heading(_, let line):
            return line.plainText
        case .unorderedList(let items):
            return items.map { "• " + $0.plainText }.joined(separator: "\n")
        case .orderedList(let items):
            return items.map { "\($0.number). " + $0.line.plainText }.joined(separator: "\n")
        case .blockquote(let lines):
            return lines.map(\.plainText).joined(separator: "\n")
        case .blankLine:
            return ""
        }
    }

    /// Deterministic 64-bit FNV-1a hash of the block's structural content for fast diffing.
    private static func computeContentHash(for kind: MarkdownBlockKind) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037

        func mix(_ byte: UInt8) {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }

        func mixString(_ value: String) {
            for byte in value.utf8 {
                mix(byte)
            }
            mix(0xFF)
        }

        func mixInt(_ value: Int) {
            var bits = UInt64(bitPattern: Int64(value))
            for _ in 0..<8 {
                mix(UInt8(truncatingIfNeeded: bits))
                bits >>= 8
            }
        }

        func mixLine(_ line: MarkdownInlineLineIR) {
            mixString(line.rawContent)
            mixInt(line.runs.count)
            for run in line.runs {
                mixString(run.text)
                var flags: UInt8 = 0
                if run.isCode { flags |= 1 << 0 }
                if run.isStrong { flags |= 1 << 1 }
                if run.isEmphasized { flags |= 1 << 2 }
                if run.isStrikethrough { flags |= 1 << 3 }
                mix(flags)
                if let url = run.link {
                    mix(1)
                    mixString(url.absoluteString)
                } else {
                    mix(0)
                }
            }
        }

        switch kind {
        case .paragraph(let lines):
            mix(1)
            mixInt(lines.count)
            for line in lines { mixLine(line) }
        case .heading(let level, let line):
            mix(2)
            mixInt(level)
            mixLine(line)
        case .unorderedList(let items):
            mix(3)
            mixInt(items.count)
            for item in items { mixLine(item) }
        case .orderedList(let items):
            mix(4)
            mixInt(items.count)
            for item in items {
                mixInt(item.number)
                mixLine(item.line)
            }
        case .blockquote(let lines):
            mix(5)
            mixInt(lines.count)
            for line in lines { mixLine(line) }
        case .blankLine:
            mix(6)
        }

        return hash
    }
}

/// Complete pure-Swift `Sendable` document IR.
public struct MarkdownDocumentIR: Equatable, Sendable {
    public let blocks: [MarkdownBlockIR]
    public let plainText: String
    public let totalPlainUTF16Length: Int

    public init(blocks: [MarkdownBlockIR]) {
        self.blocks = blocks
        let joined = blocks.map(\.plainText).joined(separator: "\n")
        self.plainText = joined
        self.totalPlainUTF16Length = joined.utf16.count
    }
}

/// Minimal contiguous UTF-16 patch describing how to transform an existing rendered `NSTextStorage`
/// from `oldBlocks` to `newBlocks` without re-rendering unchanged prefix or suffix blocks.
public struct MarkdownBlockPatch: Equatable, Sendable {
    public let expectedPreviousUTF16Length: Int
    public let utf16Range: NSRange
    public let replacementBlocks: [MarkdownBlockIR]
    public let leadingNewline: Bool
    public let trailingNewline: Bool

    public var isNoOp: Bool {
        utf16Range.length == 0
            && replacementBlocks.isEmpty
            && !leadingNewline
            && !trailingNewline
    }

    public init(
        expectedPreviousUTF16Length: Int,
        utf16Range: NSRange,
        replacementBlocks: [MarkdownBlockIR],
        leadingNewline: Bool,
        trailingNewline: Bool
    ) {
        self.expectedPreviousUTF16Length = expectedPreviousUTF16Length
        self.utf16Range = utf16Range
        self.replacementBlocks = replacementBlocks
        self.leadingNewline = leadingNewline
        self.trailingNewline = trailingNewline
    }
}

/// Outcome of applying a `MarkdownIncrementalUpdate` to an `NSTextStorage`.
public enum MarkdownPatchOutcome: Equatable, Sendable {
    case noOp
    case patchedIncrementally
    case replacedFullDocument
}

/// Computes minimal contiguous block-level UTF-16 diffs between two `[MarkdownBlockIR]` snapshots.
public enum MarkdownBlockDiffer {
    public static func diff(
        oldBlocks: [MarkdownBlockIR],
        newBlocks: [MarkdownBlockIR]
    ) -> MarkdownBlockPatch {
        let oldCount = oldBlocks.count
        let newCount = newBlocks.count

        // Compute UTF-16 start/end offsets of each old block in the joined plain/attributed string.
        var oldStarts: [Int] = []
        var oldEnds: [Int] = []
        oldStarts.reserveCapacity(oldCount)
        oldEnds.reserveCapacity(oldCount)
        var cursor = 0
        for (idx, block) in oldBlocks.enumerated() {
            if idx > 0 {
                cursor += 1 // "\n" separator between adjacent blocks
            }
            oldStarts.append(cursor)
            cursor += block.plainUTF16Length
            oldEnds.append(cursor)
        }
        let oldTotalLength = cursor

        let minCount = min(oldCount, newCount)
        var prefixCount = 0
        while prefixCount < minCount, oldBlocks[prefixCount] == newBlocks[prefixCount] {
            prefixCount += 1
        }

        var suffixCount = 0
        let maxSuffix = minCount - prefixCount
        while suffixCount < maxSuffix,
              oldBlocks[oldCount - 1 - suffixCount] == newBlocks[newCount - 1 - suffixCount] {
            suffixCount += 1
        }

        let oldMidStart = prefixCount
        let oldMidEnd = oldCount - suffixCount
        let newMidStart = prefixCount
        let newMidEnd = newCount - suffixCount

        let oldMidEmpty = oldMidStart == oldMidEnd
        let newMidEmpty = newMidStart == newMidEnd

        if oldMidEmpty && newMidEmpty {
            return MarkdownBlockPatch(
                expectedPreviousUTF16Length: oldTotalLength,
                utf16Range: NSRange(location: 0, length: 0),
                replacementBlocks: [],
                leadingNewline: false,
                trailingNewline: false
            )
        }

        let replacement = Array(newBlocks[newMidStart..<newMidEnd])

        // Case 1: Replacing one or more old blocks with one or more new blocks.
        // Surrounding "\n" separators already exist outside [start, end).
        if !oldMidEmpty && !newMidEmpty {
            let replaceStart = oldStarts[oldMidStart]
            let replaceEnd = oldEnds[oldMidEnd - 1]
            return MarkdownBlockPatch(
                expectedPreviousUTF16Length: oldTotalLength,
                utf16Range: NSRange(location: replaceStart, length: replaceEnd - replaceStart),
                replacementBlocks: replacement,
                leadingNewline: false,
                trailingNewline: false
            )
        }

        // Case 2: Pure insertion (oldMidEmpty && !newMidEmpty).
        if oldMidEmpty {
            if oldCount == 0 {
                return MarkdownBlockPatch(
                    expectedPreviousUTF16Length: 0,
                    utf16Range: NSRange(location: 0, length: 0),
                    replacementBlocks: replacement,
                    leadingNewline: false,
                    trailingNewline: false
                )
            }
            if prefixCount == oldCount {
                // Appending after the last block: prepend "\n".
                return MarkdownBlockPatch(
                    expectedPreviousUTF16Length: oldTotalLength,
                    utf16Range: NSRange(location: oldTotalLength, length: 0),
                    replacementBlocks: replacement,
                    leadingNewline: true,
                    trailingNewline: false
                )
            }
            // Inserting before oldBlocks[prefixCount]: append "\n".
            return MarkdownBlockPatch(
                expectedPreviousUTF16Length: oldTotalLength,
                utf16Range: NSRange(location: oldStarts[prefixCount], length: 0),
                replacementBlocks: replacement,
                leadingNewline: false,
                trailingNewline: true
            )
        }

        // Case 3: Pure deletion (!oldMidEmpty && newMidEmpty).
        if newCount == 0 {
            return MarkdownBlockPatch(
                expectedPreviousUTF16Length: oldTotalLength,
                utf16Range: NSRange(location: 0, length: oldTotalLength),
                replacementBlocks: [],
                leadingNewline: false,
                trailingNewline: false
            )
        }
        if prefixCount == 0 {
            // Deleting from the start: also remove the trailing "\n" before the first surviving block.
            let deleteEnd = oldStarts[oldMidEnd]
            return MarkdownBlockPatch(
                expectedPreviousUTF16Length: oldTotalLength,
                utf16Range: NSRange(location: 0, length: deleteEnd),
                replacementBlocks: [],
                leadingNewline: false,
                trailingNewline: false
            )
        }
        // Deleting from the middle or end: also remove the leading "\n" after the previous surviving block.
        let deleteStart = oldEnds[prefixCount - 1]
        let deleteEnd = oldEnds[oldMidEnd - 1]
        return MarkdownBlockPatch(
            expectedPreviousUTF16Length: oldTotalLength,
            utf16Range: NSRange(location: deleteStart, length: deleteEnd - deleteStart),
            replacementBlocks: [],
            leadingNewline: false,
            trailingNewline: false
        )
    }
}

/// Output produced by `MarkdownIncrementalPreviewActor` for main-thread `NSTextStorage` patching.
public struct MarkdownIncrementalUpdate: Equatable, Sendable {
    public let revision: UInt64
    public let patch: MarkdownBlockPatch
    public let document: MarkdownDocumentIR
    public let changedBlockCount: Int
    public let reusedBlockCount: Int

    public var plainText: String { document.plainText }

    public init(
        revision: UInt64,
        patch: MarkdownBlockPatch,
        document: MarkdownDocumentIR,
        changedBlockCount: Int,
        reusedBlockCount: Int
    ) {
        self.revision = revision
        self.patch = patch
        self.document = document
        self.changedBlockCount = changedBlockCount
        self.reusedBlockCount = reusedBlockCount
    }
}

/// Background actor that parses Markdown into `Sendable` block IR, caches prior blocks, computes
/// minimal block diffs, and drops stale or cancelled revisions before mutating cache state.
public actor MarkdownIncrementalPreviewActor {
    private var cachedBlocks: [MarkdownBlockIR] = []
    private var latestRevision: UInt64 = 0

    public init() {}

    public var cachedBlockCount: Int {
        cachedBlocks.count
    }

    public func reset() {
        cachedBlocks = []
        latestRevision = 0
    }

    /// Parses `markdown` off the main thread and computes an incremental patch against the cached
    /// block array. Returns `nil` if `revision` is older than a previously committed revision or
    /// the current task has been cancelled.
    public func compileIncremental(
        markdown: String,
        literalRanges: [NSRange] = [],
        revision: UInt64
    ) -> MarkdownIncrementalUpdate? {
        if Task.isCancelled || revision < latestRevision {
            return nil
        }

        let newBlocks = MarkdownRichTextCompiler.parseBlockIRs(markdown, literalRanges: literalRanges)

        if Task.isCancelled || revision < latestRevision {
            return nil
        }

        let patch = MarkdownBlockDiffer.diff(oldBlocks: cachedBlocks, newBlocks: newBlocks)
        let document = MarkdownDocumentIR(blocks: newBlocks)
        let changedCount = patch.replacementBlocks.count
        let reusedCount = max(0, newBlocks.count - changedCount)

        cachedBlocks = newBlocks
        latestRevision = revision

        return MarkdownIncrementalUpdate(
            revision: revision,
            patch: patch,
            document: document,
            changedBlockCount: changedCount,
            reusedBlockCount: reusedCount
        )
    }
}
