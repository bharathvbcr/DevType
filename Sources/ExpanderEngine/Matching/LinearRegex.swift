import Foundation

/// A single match produced by `LinearRegex`, including named and positional captures.
public struct LinearRegexMatch: Equatable, Sendable {
    /// Inclusive character start index in the searched buffer.
    public let startIndex: Int
    /// Exclusive character end index in the searched buffer.
    public let endIndex: Int
    /// Exact matched text slice.
    public let matchedText: String
    /// Capture dictionary containing both named captures (`"name"`) and positional captures
    /// (`"0"` for the full match, `"1"`, `"2"`, ... for capture groups).
    public let captures: [String: String]

    public init(
        startIndex: Int,
        endIndex: Int,
        matchedText: String,
        captures: [String: String] = [:]
    ) {
        self.startIndex = startIndex
        self.endIndex = endIndex
        self.matchedText = matchedText
        self.captures = captures
    }
}

/// Linear-time Thompson NFA / PikeVM regular expression engine.
///
/// Guarantees $O(n \cdot m)$ worst-case execution time with zero exponential backtracking,
/// making it safe to execute on macOS's `CGEventTap` thread for every keystroke against the
/// 64-character `CharacterRingBuffer`.
///
/// Supports Espanso / Rust `regex` syntax including named captures `(?P<name>...)` and
/// `(?<name>...)`, positional captures, character classes, Unicode shorthands (`\d`, `\w`, `\s`),
/// word boundaries (`\b`, `\B`), anchors (`^`, `$`, `\A`, `\z`), greedy/lazy quantifiers, and
/// inline flags (`(?i)`, `(?s)`, `(?m)`). Lookarounds and backreferences are rejected at compile
/// time.
public struct LinearRegex: Equatable, Sendable {
    public static let maxPatternLength = LinearRegexParser.maxPatternLength

    public let pattern: String
    public let isCaseInsensitive: Bool
    /// Number of capturing groups (excluding group 0).
    public let captureGroupCount: Int
    /// Named capture groups in declaration order.
    public let captureGroupNames: [String]

    private let instructions: [LinearRegexInstruction]
    private let namedCaptureIndices: [String: Int]

    public init(pattern: String, caseInsensitive: Bool = false) throws {
        let program = try LinearRegexParser.compile(
            pattern: pattern,
            caseInsensitive: caseInsensitive
        )
        self.pattern = pattern
        self.isCaseInsensitive = caseInsensitive
        self.captureGroupCount = program.captureGroupCount
        self.captureGroupNames = program.captureGroupNames
        self.instructions = program.instructions
        self.namedCaptureIndices = program.namedCaptureIndices
    }

    /// Compiles a pattern, returning a typed `Result` for ergonomic live validation in UI editors.
    public static func compile(
        pattern: String,
        caseInsensitive: Bool = false
    ) -> Result<LinearRegex, LinearRegexError> {
        do {
            return .success(try LinearRegex(pattern: pattern, caseInsensitive: caseInsensitive))
        } catch let error as LinearRegexError {
            return .failure(error)
        } catch {
            return .failure(.invalidQuantifier)
        }
    }

    /// Finds a non-empty match ending at `endIndex` in `chars` using lock-step PikeVM simulation.
    ///
    /// Runs in strict $O(n \cdot m)$ time where `n = endIndex` (at most 64 on `CGEventTap`) and
    /// `m = instructions.count` (bounded at compile time). Earlier start positions take priority
    /// (leftmost-first semantics).
    ///
    /// `allowsStart`, when given, admits only start positions it accepts: a refused position never
    /// spawns a thread, so the earliest *admissible* match wins in the same single pass (no
    /// retries, still linear). Callers use it for left word boundaries a match must respect.
    public func matchSuffix(
        in chars: [Character],
        endIndex: Int,
        allowsStart: ((Int) -> Bool)? = nil
    ) -> LinearRegexMatch? {
        guard endIndex > 0, endIndex <= chars.count else { return nil }
        return runPikeVM(in: chars, endIndex: endIndex, requireMatchAtEnd: true, allowsStart: allowsStart)
    }

    /// Convenience overload matching a suffix ending at `chars.count`.
    public func matchSuffix(in chars: [Character]) -> LinearRegexMatch? {
        matchSuffix(in: chars, endIndex: chars.count)
    }

    /// Finds the first (leftmost-first) match anywhere in `text`.
    public func firstMatch(in text: String) -> LinearRegexMatch? {
        let chars = Array(text)
        return runPikeVM(in: chars, endIndex: chars.count, requireMatchAtEnd: false)
    }

    // MARK: - PikeVM execution

    private struct Thread {
        var pc: Int
        var saved: [Int]
    }

    private func runPikeVM(
        in chars: [Character],
        endIndex: Int,
        requireMatchAtEnd: Bool,
        allowsStart: ((Int) -> Bool)? = nil
    ) -> LinearRegexMatch? {
        let slotCount = (captureGroupCount + 1) * 2
        let emptySaved = [Int](repeating: -1, count: slotCount)
        let instructionCount = instructions.count

        var visitedGen = [Int](repeating: 0, count: instructionCount)
        var gen = 1
        var currentThreads: [Thread] = []
        var nextThreads: [Thread] = []
        currentThreads.reserveCapacity(min(instructionCount, 64))
        nextThreads.reserveCapacity(min(instructionCount, 64))

        var bestFirstMatch: [Int]?

        if allowsStart?(0) ?? true {
            addThread(
                pc: 0,
                saved: emptySaved,
                pos: 0,
                chars: chars,
                endIndex: endIndex,
                gen: gen,
                visitedGen: &visitedGen,
                into: &currentThreads
            )
        }

        for pos in 0...endIndex {
            if pos == endIndex {
                for thread in currentThreads {
                    if case .match = instructions[thread.pc] {
                        if requireMatchAtEnd {
                            let matchStart = thread.saved[0]
                            let matchEnd = thread.saved[1]
                            if matchStart >= 0 && matchEnd == endIndex && matchStart < matchEnd {
                                return buildMatch(from: thread.saved, chars: chars)
                            }
                        } else if bestFirstMatch == nil {
                            bestFirstMatch = thread.saved
                            break
                        }
                    }
                }
                break
            }

            let ch = chars[pos]
            nextThreads.removeAll(keepingCapacity: true)
            gen += 1
            var matchedHigherPriority = false

            for thread in currentThreads {
                switch instructions[thread.pc] {
                case .char(let expected, let expectedLower, let caseInsensitive):
                    if Self.charMatches(
                        ch,
                        expected: expected,
                        expectedLower: expectedLower,
                        caseInsensitive: caseInsensitive
                    ) {
                        addThread(
                            pc: thread.pc + 1,
                            saved: thread.saved,
                            pos: pos + 1,
                            chars: chars,
                            endIndex: endIndex,
                            gen: gen,
                            visitedGen: &visitedGen,
                            into: &nextThreads
                        )
                    }
                case .any(let dotMatchesNewline):
                    if dotMatchesNewline || ch != "\n" {
                        addThread(
                            pc: thread.pc + 1,
                            saved: thread.saved,
                            pos: pos + 1,
                            chars: chars,
                            endIndex: endIndex,
                            gen: gen,
                            visitedGen: &visitedGen,
                            into: &nextThreads
                        )
                    }
                case .charClass(let charClass, let caseInsensitive):
                    if charClass.matches(ch, caseInsensitive: caseInsensitive) {
                        addThread(
                            pc: thread.pc + 1,
                            saved: thread.saved,
                            pos: pos + 1,
                            chars: chars,
                            endIndex: endIndex,
                            gen: gen,
                            visitedGen: &visitedGen,
                            into: &nextThreads
                        )
                    }
                case .match:
                    if !requireMatchAtEnd {
                        // Leftmost-first: record this match and prune lower-priority threads.
                        bestFirstMatch = thread.saved
                        matchedHigherPriority = true
                    }
                case .assert, .split, .jump, .save:
                    break
                }
                if matchedHigherPriority {
                    break
                }
            }

            // Spawn a new start thread at `pos + 1` with lower priority than any surviving thread
            // so earlier start positions always win (leftmost-first).
            if requireMatchAtEnd || bestFirstMatch == nil, allowsStart?(pos + 1) ?? true {
                addThread(
                    pc: 0,
                    saved: emptySaved,
                    pos: pos + 1,
                    chars: chars,
                    endIndex: endIndex,
                    gen: gen,
                    visitedGen: &visitedGen,
                    into: &nextThreads
                )
            }

            swap(&currentThreads, &nextThreads)
            if !requireMatchAtEnd && currentThreads.isEmpty && bestFirstMatch != nil {
                break
            }
        }

        if let bestFirstMatch {
            return buildMatch(from: bestFirstMatch, chars: chars)
        }
        return nil
    }

    private func addThread(
        pc: Int,
        saved: [Int],
        pos: Int,
        chars: [Character],
        endIndex: Int,
        gen: Int,
        visitedGen: inout [Int],
        into list: inout [Thread]
    ) {
        // Explicit worklist stack avoids deep Swift call-stack recursion on complex alternations.
        var stack: [(pc: Int, saved: [Int])] = [(pc, saved)]
        while let current = stack.popLast() {
            let currentPC = current.pc
            guard currentPC < instructions.count else { continue }
            if visitedGen[currentPC] == gen {
                continue
            }
            visitedGen[currentPC] = gen

            switch instructions[currentPC] {
            case .jump(let target):
                stack.append((target, current.saved))
            case .split(let preferred, let fallback):
                // Push fallback first so preferred is popped and explored first.
                stack.append((fallback, current.saved))
                stack.append((preferred, current.saved))
            case .save(let slot):
                var updated = current.saved
                if slot < updated.count {
                    updated[slot] = pos
                }
                stack.append((currentPC + 1, updated))
            case .assert(let assertion):
                if Self.evaluateAssertion(assertion, at: pos, in: chars, endIndex: endIndex) {
                    stack.append((currentPC + 1, current.saved))
                }
            case .char, .any, .charClass, .match:
                list.append(Thread(pc: currentPC, saved: current.saved))
            }
        }
    }

    private func buildMatch(from saved: [Int], chars: [Character]) -> LinearRegexMatch {
        let start = max(0, saved[0])
        let end = max(start, min(saved[1], chars.count))
        let fullText = String(chars[start..<end])

        var captures: [String: String] = ["0": fullText]
        captures.reserveCapacity(1 + captureGroupCount + namedCaptureIndices.count)

        if captureGroupCount > 0 {
            for groupIndex in 1...captureGroupCount {
                let gStart = saved[groupIndex * 2]
                let gEnd = saved[groupIndex * 2 + 1]
                if gStart >= 0 && gEnd >= gStart && gEnd <= chars.count {
                    captures[String(groupIndex)] = String(chars[gStart..<gEnd])
                }
            }
            for (name, groupIndex) in namedCaptureIndices {
                if let value = captures[String(groupIndex)] {
                    captures[name] = value
                }
            }
        }

        return LinearRegexMatch(
            startIndex: start,
            endIndex: end,
            matchedText: fullText,
            captures: captures
        )
    }

    private static func charMatches(
        _ ch: Character,
        expected: Character,
        expectedLower: String,
        caseInsensitive: Bool
    ) -> Bool {
        if ch == expected { return true }
        guard caseInsensitive else { return false }
        if let a = ch.asciiValue, let b = expected.asciiValue {
            let la = (a >= 65 && a <= 90) ? (a + 32) : a
            let lb = (b >= 65 && b <= 90) ? (b + 32) : b
            return la == lb
        }
        return String(ch).lowercased() == expectedLower
    }

    private static func evaluateAssertion(
        _ assertion: LinearRegexAssertion,
        at pos: Int,
        in chars: [Character],
        endIndex: Int
    ) -> Bool {
        switch assertion {
        case .startOfInput:
            return pos == 0
        case .endOfInput:
            return pos == endIndex
        case .startOfLine:
            return pos == 0 || chars[pos - 1] == "\n"
        case .endOfLine:
            return pos == endIndex || chars[pos] == "\n"
        case .wordBoundary:
            let leftIsWord = pos > 0 && AbbreviationMatcher.isWordCharacter(chars[pos - 1])
            let rightIsWord = pos < endIndex && AbbreviationMatcher.isWordCharacter(chars[pos])
            return leftIsWord != rightIsWord
        case .nonWordBoundary:
            let leftIsWord = pos > 0 && AbbreviationMatcher.isWordCharacter(chars[pos - 1])
            let rightIsWord = pos < endIndex && AbbreviationMatcher.isWordCharacter(chars[pos])
            return leftIsWord == rightIsWord
        }
    }
}
