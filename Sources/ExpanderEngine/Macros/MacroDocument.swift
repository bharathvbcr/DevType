import Foundation

public enum MacroRenderFailure: String, Error, Equatable {
    case sizeLimit, workLimit, invalidStructure, sourceChanged, scriptExecutionFailed

    public var message: String {
        switch self {
        case .sizeLimit: return "Expansion exceeds the template size limit"
        case .workLimit: return "Expansion exceeds the template work limit"
        case .sourceChanged: return "The render operation belongs to a different template"
        case .invalidStructure: return "Template transformations overlap or have invalid boundaries"
        case .scriptExecutionFailed: return "Shell or script macro failed to execute"
        }
    }
}

/// Text plus literal provenance, zero-width cursor anchors, and pending transformations.
/// Generated values never become template source; offsets are resolved only after rendering.
struct MacroDocument {
    static let maximumUTF16 = 1_048_576
    static let maximumOperations = 4096
    static let maximumWork = 16_777_216

    enum OperationKind { case tag, transform([TextCaseTransform]) }
    struct Operation {
        var range: NSRange
        let kind: OperationKind
        var occurrence: Int = 0
    }
    struct KeyAnchor: Equatable {
        var offset: Int
        let name: String
        let order: Int
    }

    private(set) var text = ""
    private(set) var length = 0
    private(set) var literals: [NSRange] = []
    private(set) var fieldRanges: [(fieldID: Int, range: NSRange)] = []
    private(set) var cursors: [Int] = []
    private(set) var keys: [KeyAnchor] = []
    private var nextKeyOrder = 0
    var operations: [Operation] = []
    var failure: MacroRenderFailure?

    init(_ text: String = "", literal: Bool = false) { append(text, literal: literal) }

    mutating func append(_ value: String, literal: Bool = false, fieldID: Int? = nil) {
        guard failure == nil else { return }
        let count = value.utf16.prefix(Self.maximumUTF16 + 1).count
        guard count <= Self.maximumUTF16 - length else { failure = .sizeLimit; return }
        let span = NSRange(location: length, length: count)
        if literal, count > 0 { literals.append(span) }
        if let fieldID, count > 0 { fieldRanges.append((fieldID: fieldID, range: span)) }
        text += value
        length += count
    }

    mutating func addFieldRange(fieldID: Int, from start: Int) {
        guard failure == nil, start >= 0, start <= length else { return }
        let spanLength = length - start
        guard spanLength > 0 else { return }
        fieldRanges.append((fieldID: fieldID, range: NSRange(location: start, length: spanLength)))
    }

    func groupedFieldRanges() -> [Int: [NSRange]] {
        var grouped: [Int: [NSRange]] = [:]
        for entry in fieldRanges where entry.range.length > 0 {
            grouped[entry.fieldID, default: []].append(entry.range)
        }
        return grouped
    }

    mutating func cursor() { cursors.append(length) }

    mutating func key(_ name: String) {
        guard failure == nil else { return }
        keys.append(KeyAnchor(offset: length, name: name, order: nextKeyOrder))
        nextKeyOrder += 1
        if keys.count > Self.maximumOperations { failure = .workLimit }
    }

    func orderedKeyNames() -> [String] {
        guard failure == nil else { return [] }
        return sortedKeys().map(\.name)
    }

    func segments() -> [ExpansionSegment] {
        guard failure == nil else { return [] }
        let ordered = sortedKeys()
        guard !ordered.isEmpty else {
            return text.isEmpty ? [] : [.text(text, literalRanges: literals)]
        }
        let source = text as NSString
        var result: [ExpansionSegment] = []
        var position = 0
        for anchor in ordered {
            let split = min(max(anchor.offset, position), length)
            if split > position {
                let range = NSRange(location: position, length: split - position)
                let piece = source.substring(with: range)
                let pieceLiterals = literals.compactMap { literal -> NSRange? in
                    let intersection = NSIntersectionRange(literal, range)
                    return intersection.length == 0
                        ? nil
                        : NSRange(location: intersection.location - position, length: intersection.length)
                }
                result.append(.text(piece, literalRanges: pieceLiterals))
            }
            result.append(.key(anchor.name))
            position = split
        }
        if position < length {
            let range = NSRange(location: position, length: length - position)
            let piece = source.substring(with: range)
            let pieceLiterals = literals.compactMap { literal -> NSRange? in
                let intersection = NSIntersectionRange(literal, range)
                return intersection.length == 0
                    ? nil
                    : NSRange(location: intersection.location - position, length: intersection.length)
            }
            result.append(.text(piece, literalRanges: pieceLiterals))
        }
        return result
    }

    private func sortedKeys() -> [KeyAnchor] {
        keys.sorted { lhs, rhs in
            if lhs.offset != rhs.offset { return lhs.offset < rhs.offset }
            return lhs.order < rhs.order
        }
    }

    mutating func addCase(_ transform: TextCaseTransform, from start: Int) {
        addCase([transform], from: start)
    }

    mutating func addCase(_ transforms: [TextCaseTransform], from start: Int) {
        guard !transforms.isEmpty, start >= 0, start <= length else { failure = .invalidStructure; return }
        guard transforms.count <= Self.maximumOperations else { failure = .workLimit; return }
        operations.append(Operation(range: NSRange(location: start, length: length - start), kind: .transform(transforms)))
        if operations.count > Self.maximumOperations { failure = .workLimit }
    }

    /// Every literal UTF-16 unit is masked only for lexing; actual content remains intact.
    /// The projection has exactly the original UTF-16 length, including astral characters.
    var templateProjection: [UInt16] {
        var units = Array(text.utf16)
        for range in literals {
            for i in range.location..<(range.location + range.length) { units[i] = 32 }
        }
        return units
    }

    mutating func compileMustacheTags() {
        let units = templateProjection
        var stack: [(start: Int, occurrence: Int)] = []
        var ordinal = 0
        var index = 0
        while index + 1 < units.count {
            if units[index] == 123, units[index + 1] == 123 {
                stack.append((index, ordinal))
                ordinal += 1
                if stack.count + operations.count > Self.maximumOperations { failure = .workLimit; return }
                index += 2
            } else if units[index] == 125, units[index + 1] == 125 {
                if let start = stack.popLast() {
                    operations.append(Operation(range: NSRange(location: start.start, length: index + 2 - start.start), kind: .tag, occurrence: start.occurrence))
                    if operations.count > Self.maximumOperations { failure = .workLimit; return }
                }
                index += 2
            } else { index += 1 }
        }
    }

    func isSource(_ range: NSRange) -> Bool {
        !literals.contains { NSIntersectionRange($0, range).length > 0 }
    }

    /// Compiles Mustache tags (when `resolveMustache` is true) and evaluates all pending
    /// operations innermost-first under `maximumWork`, preserving literal provenance.
    mutating func evaluate(
        using evaluator: some MustacheTagEvaluator,
        resolveMustache: Bool = true
    ) {
        if resolveMustache, failure == nil {
            compileMustacheTags()
        }
        var work = 0
        while failure == nil, !operations.isEmpty {
            guard length <= Self.maximumWork - work else {
                failure = .workLimit
                break
            }
            work += length
            guard let index = operations.indices.min(by: { left, right in
                let a = operations[left], b = operations[right]
                if a.range.length != b.range.length { return a.range.length < b.range.length }
                if a.range.location != b.range.location { return a.range.location > b.range.location }
                if case .tag = a.kind, case .transform = b.kind { return true }
                return false
            }) else { break }
            let operation = operations.remove(at: index)
            switch operation.kind {
            case .transform(let transforms):
                let extraSteps = max(0, transforms.count - 1)
                if extraSteps > 0 {
                    let extraWork = extraSteps * operation.range.length
                    guard extraWork <= Self.maximumWork - work else {
                        failure = .workLimit
                        break
                    }
                    work += extraWork
                }
                let body = slice(operation.range).transformed(transforms, locale: evaluator.locale)
                replace(operation.range, with: body, mapsInteriorCursors: true)
            case .tag:
                let bodyRange = NSRange(location: operation.range.location + 2, length: operation.range.length - 4)
                let body = (text as NSString).substring(with: bodyRange)
                let name = MustacheTagParser.commandName(in: body)
                guard isSource(NSRange(location: bodyRange.location, length: name.utf16.count)) else { continue }
                let tag = MustacheTagParser.parse(
                    body: body,
                    bodyRange: bodyRange,
                    captureNames: evaluator.captureNames
                )
                if case .transformChain(let transforms, let innerRange) = tag {
                    guard transforms.count <= Self.maximumOperations else {
                        failure = .workLimit
                        break
                    }
                    let extraWork = max(0, transforms.count - 1) * innerRange.length
                    guard extraWork <= Self.maximumWork - work else {
                        failure = .workLimit
                        break
                    }
                    work += extraWork
                }
                switch evaluator.evaluate(tag, in: self, occurrence: operation.occurrence) {
                case .unchanged:
                    break
                case .replace(let replacement, let mapsInteriorCursors):
                    replace(operation.range, with: replacement, mapsInteriorCursors: mapsInteriorCursors)
                case .fail(let reason):
                    failure = reason
                }
            }
        }
    }

    func slice(_ range: NSRange) -> MacroDocument {
        var result = MacroDocument((text as NSString).substring(with: range))
        let end = range.location + range.length
        result.literals = literals.compactMap {
            let intersection = NSIntersectionRange($0, range)
            return intersection.length == 0 ? nil : NSRange(location: intersection.location - range.location, length: intersection.length)
        }
        result.fieldRanges = fieldRanges.compactMap { entry in
            let intersection = NSIntersectionRange(entry.range, range)
            guard intersection.length > 0 else { return nil }
            return (
                fieldID: entry.fieldID,
                range: NSRange(location: intersection.location - range.location, length: intersection.length)
            )
        }
        result.cursors = cursors.filter { $0 >= range.location && $0 <= end }.map { $0 - range.location }
        result.keys = keys.compactMap { anchor in
            guard anchor.offset >= range.location && anchor.offset <= end else { return nil }
            return KeyAnchor(offset: anchor.offset - range.location, name: anchor.name, order: anchor.order)
        }
        result.nextKeyOrder = nextKeyOrder
        return result
    }

    /// Enhancement plan 1.4: the typed trigger's case, applied to template-authored text only.
    ///
    /// Literal ranges keep their case — fill-in values, the clipboard, dates and every generated
    /// value, plus spans an explicit `{{upper:…}}`-style transform already shaped. `.firstUpper`
    /// follows Espanso and touches only the output's first character, and only when that
    /// character is template text. Cursor anchors are remapped: uppercasing can change UTF-16
    /// length (ß → SS).
    func propagatingCase(_ shape: TriggerCaseShape, locale: Locale) -> MacroDocument {
        guard failure == nil, shape != .asWritten, length > 0 else { return self }
        var segments: [(range: NSRange, literal: Bool)] = []
        var position = 0
        for literal in literals.sorted(by: { $0.location < $1.location }) where literal.length > 0 {
            if literal.location > position {
                segments.append((NSRange(location: position, length: literal.location - position), false))
            }
            segments.append((literal, true))
            position = literal.location + literal.length
        }
        if position < length { segments.append((NSRange(location: position, length: length - position), false)) }

        let source = text as NSString
        let shaping: (String, Int) -> String = { piece, location in
            switch shape {
            case .asWritten:
                return piece
            case .allUpper:
                return TextCaseTransform.upper.apply(to: piece, locale: locale)
            case .firstUpper:
                guard location == 0, let first = piece.first else { return piece }
                return TextCaseTransform.upper.apply(to: String(first), locale: locale) + piece.dropFirst()
            }
        }
        var result = MacroDocument()
        var mapped = Array(repeating: 0, count: cursors.count)
        var pendingCursors = Set(cursors.indices)
        var mappedKeys = keys
        var pendingKeys = Set(keys.indices)
        var fieldOffsets: [Int] = []
        fieldOffsets.reserveCapacity(fieldRanges.count * 2)
        for entry in fieldRanges {
            fieldOffsets.append(entry.range.location)
            fieldOffsets.append(entry.range.location + entry.range.length)
        }
        var mappedFieldOffsets = Array(repeating: 0, count: fieldOffsets.count)
        var pendingFieldOffsets = Set(fieldOffsets.indices)

        for segment in segments {
            let piece = source.substring(with: segment.range)
            let end = segment.range.location + segment.range.length
            for index in pendingCursors where cursors[index] >= segment.range.location && cursors[index] < end {
                let prefix = source.substring(
                    with: NSRange(location: segment.range.location, length: cursors[index] - segment.range.location)
                )
                let shapedPrefix = segment.literal ? prefix : shaping(prefix, segment.range.location)
                mapped[index] = result.length + shapedPrefix.utf16.count
                pendingCursors.remove(index)
            }
            for index in pendingKeys where keys[index].offset >= segment.range.location && keys[index].offset < end {
                let prefix = source.substring(
                    with: NSRange(location: segment.range.location, length: keys[index].offset - segment.range.location)
                )
                let shapedPrefix = segment.literal ? prefix : shaping(prefix, segment.range.location)
                mappedKeys[index].offset = result.length + shapedPrefix.utf16.count
                pendingKeys.remove(index)
            }
            for index in pendingFieldOffsets where fieldOffsets[index] >= segment.range.location && fieldOffsets[index] < end {
                let prefix = source.substring(
                    with: NSRange(location: segment.range.location, length: fieldOffsets[index] - segment.range.location)
                )
                let shapedPrefix = segment.literal ? prefix : shaping(prefix, segment.range.location)
                mappedFieldOffsets[index] = result.length + shapedPrefix.utf16.count
                pendingFieldOffsets.remove(index)
            }
            result.append(segment.literal ? piece : shaping(piece, segment.range.location), literal: segment.literal)
        }
        for index in pendingCursors { mapped[index] = result.length }
        for index in pendingKeys { mappedKeys[index].offset = result.length }
        for index in pendingFieldOffsets { mappedFieldOffsets[index] = result.length }
        result.cursors = mapped
        result.keys = mappedKeys
        result.nextKeyOrder = nextKeyOrder
        result.fieldRanges = fieldRanges.enumerated().compactMap { idx, entry in
            let start = mappedFieldOffsets[idx * 2]
            let end = mappedFieldOffsets[idx * 2 + 1]
            let span = end - start
            guard span > 0 else { return nil }
            return (fieldID: entry.fieldID, range: NSRange(location: start, length: span))
        }
        return result
    }

    func transformed(_ transform: TextCaseTransform, locale: Locale) -> MacroDocument {
        transformed([transform], locale: locale)
    }

    func transformed(_ transforms: [TextCaseTransform], locale: Locale) -> MacroDocument {
        guard transforms.count <= Self.maximumOperations else {
            var failed = MacroDocument()
            failed.failure = .workLimit
            return failed
        }
        var current = self
        for transform in transforms {
            guard current.failure == nil else { break }
            current = current.applyingSingleTransform(transform, locale: locale)
        }
        return current
    }

    private func applyingSingleTransform(_ transform: TextCaseTransform, locale: Locale) -> MacroDocument {
        var result = MacroDocument(transform.apply(to: text, locale: locale), literal: true)
        guard result.failure == nil else { return result }
        result.cursors = transform.transformedCursorOffsets(in: text, offsets: cursors, locale: locale)
        if !keys.isEmpty {
            let mappedOffsets = transform.transformedCursorOffsets(
                in: text, offsets: keys.map(\.offset), locale: locale
            )
            result.keys = keys.enumerated().map { idx, anchor in
                KeyAnchor(offset: mappedOffsets[idx], name: anchor.name, order: anchor.order)
            }
        }
        result.nextKeyOrder = nextKeyOrder
        if !fieldRanges.isEmpty {
            var boundaries: [Int] = []
            boundaries.reserveCapacity(fieldRanges.count * 2)
            for entry in fieldRanges {
                boundaries.append(entry.range.location)
                boundaries.append(entry.range.location + entry.range.length)
            }
            let mapped = transform.transformedCursorOffsets(in: text, offsets: boundaries, locale: locale)
            result.fieldRanges = fieldRanges.enumerated().compactMap { idx, entry in
                let start = mapped[idx * 2]
                let end = mapped[idx * 2 + 1]
                let span = end - start
                guard start >= 0, end <= result.length, span > 0 else { return nil }
                return (fieldID: entry.fieldID, range: NSRange(location: start, length: span))
            }
        }
        if result.cursors.contains(where: { $0 < 0 || $0 > result.length })
            || result.keys.contains(where: { $0.offset < 0 || $0.offset > result.length }) {
            result.failure = .invalidStructure
        }
        return result
    }

    mutating func replace(_ range: NSRange, with replacement: MacroDocument, mapsInteriorCursors: Bool = false) {
        guard failure == nil else { return }
        if let reason = replacement.failure { failure = reason; return }
        guard range.location >= 0, range.length >= 0, range.location <= length,
              range.length <= length - range.location else { failure = .invalidStructure; return }
        let end = range.location + range.length
        let delta = replacement.length - range.length
        guard replacement.length <= Self.maximumUTF16 - (length - range.length) else { failure = .sizeLimit; return }
        var updated: [Operation] = []
        for var operation in operations {
            let otherEnd = operation.range.location + operation.range.length
            if operation.range.location >= end {
                operation.range.location += delta
            } else if otherEnd <= range.location {
                // Entirely before the replacement.
            } else if operation.range.location <= range.location, otherEnd >= end {
                operation.range.length += delta
            } else if operation.range.location >= range.location, otherEnd <= end {
                continue
            } else { failure = .invalidStructure; return }
            updated.append(operation)
        }
        cursors = cursors.compactMap { offset in
            if offset <= range.location { return offset }
            if offset >= end { return offset + delta }
            return mapsInteriorCursors ? nil : range.location + replacement.length
        } + replacement.cursors.map { range.location + $0 }
        let replacementOrders = mapsInteriorCursors ? Set(replacement.keys.map(\.order)) : []
        let retainedKeys = keys.compactMap { anchor -> KeyAnchor? in
            if mapsInteriorCursors, replacementOrders.contains(anchor.order) { return nil }
            if anchor.offset <= range.location { return anchor }
            if anchor.offset >= end {
                return KeyAnchor(offset: anchor.offset + delta, name: anchor.name, order: anchor.order)
            }
            return mapsInteriorCursors
                ? nil
                : KeyAnchor(offset: range.location + replacement.length, name: anchor.name, order: anchor.order)
        }
        let insertedKeys = replacement.keys.map { anchor in
            KeyAnchor(offset: range.location + anchor.offset, name: anchor.name, order: anchor.order)
        }
        keys = (retainedKeys + insertedKeys).sorted { lhs, rhs in
            if lhs.offset != rhs.offset { return lhs.offset < rhs.offset }
            return lhs.order < rhs.order
        }
        nextKeyOrder = max(nextKeyOrder, replacement.nextKeyOrder)
        var retained: [NSRange] = []
        for literal in literals {
            let literalEnd = literal.location + literal.length
            if literal.location < range.location {
                let count = min(literalEnd, range.location) - literal.location
                if count > 0 { retained.append(NSRange(location: literal.location, length: count)) }
            }
            if literalEnd > end {
                let start = max(literal.location, end)
                retained.append(NSRange(location: start + delta, length: literalEnd - start))
            }
        }
        literals = retained + replacement.literals.map { NSRange(location: range.location + $0.location, length: $0.length) }
        var retainedFields: [(fieldID: Int, range: NSRange)] = []
        for entry in fieldRanges {
            let entryEnd = entry.range.location + entry.range.length
            if entry.range.location >= end {
                retainedFields.append((fieldID: entry.fieldID, range: NSRange(location: entry.range.location + delta, length: entry.range.length)))
            } else if entryEnd <= range.location {
                retainedFields.append(entry)
            } else if entry.range.location <= range.location, entryEnd >= end {
                let newLength = entry.range.length + delta
                if newLength > 0 {
                    retainedFields.append((fieldID: entry.fieldID, range: NSRange(location: entry.range.location, length: newLength)))
                }
            } else {
                if entry.range.location < range.location {
                    let count = min(entryEnd, range.location) - entry.range.location
                    if count > 0 {
                        retainedFields.append((fieldID: entry.fieldID, range: NSRange(location: entry.range.location, length: count)))
                    }
                }
                if entryEnd > end {
                    let start = max(entry.range.location, end)
                    retainedFields.append((fieldID: entry.fieldID, range: NSRange(location: start + delta, length: entryEnd - start)))
                }
            }
        }
        fieldRanges = retainedFields + replacement.fieldRanges.map {
            (fieldID: $0.fieldID, range: NSRange(location: range.location + $0.range.location, length: $0.range.length))
        }
        text = (text as NSString).replacingCharacters(in: range, with: replacement.text)
        length += delta
        operations = updated
    }
}
