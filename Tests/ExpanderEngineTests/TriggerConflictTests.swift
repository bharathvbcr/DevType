import BenchmarkTestSupport
import XCTest
@testable import ExpanderEngine

/// §1.9 — `sanitize` used to silently drop empty-trigger and duplicate-trigger snippets on every
/// save *and* every load, so duplicating a snippet and editing the body before the trigger lost
/// it. Sanitizing is now a no-op and the problem is *reported* instead.
///
/// The subtle case is `caseShadow`: the old de-dup key was case-**sensitive** while
/// `AbbreviationMatcher` de-dupes on `lowercased()`, so `:Hi` and `:hi` both survive to disk and
/// one of them is silently shadowed at match time.
final class TriggerConflictTests: XCTestCase {

    private func snippet(
        _ trigger: String,
        title: String = "S",
        caseSensitive: Bool = false
    ) -> SnippetModel {
        SnippetModel(
            title: title,
            triggerKeyword: trigger,
            replacementText: "x",
            isCaseSensitive: caseSensitive
        )
    }

    private func group(_ name: String, _ snippets: [SnippetModel]) -> SnippetGroup {
        SnippetGroup(name: name, snippets: snippets)
    }

    // MARK: - Clean libraries

    func testNoConflictsInACleanLibrary() {
        let groups = [group("General", [snippet(":a"), snippet(":b"), snippet(":c")])]
        XCTAssertTrue(SnippetStore.triggerConflicts(in: groups).isEmpty)
    }

    func testEmptyLibraryHasNoConflicts() {
        XCTAssertTrue(SnippetStore.triggerConflicts(in: []).isEmpty)
        XCTAssertTrue(SnippetStore.triggerConflicts(in: [group("General", [])]).isEmpty)
    }

    // MARK: - Empty triggers

    func testEmptyTriggersAreReportedOnceWithEverySnippetID() {
        let a = snippet("", title: "Draft A")
        let b = snippet("", title: "Draft B")
        let searchOnly = SnippetModel(
            title: "Search Only",
            triggerKeyword: "",
            replacementText: "x",
            invocationMode: .searchOnly
        )
        let groups = [group("General", [a, snippet(":ok"), b, searchOnly])]

        let conflicts = SnippetStore.triggerConflicts(in: groups)
        let empties = conflicts.filter { $0.kind == .emptyTrigger }
        XCTAssertEqual(empties.count, 1)
        XCTAssertEqual(empties.first?.trigger, "")
        XCTAssertEqual(Set(empties.first?.snippetIDs ?? []), Set([a.id, b.id]))
    }

    // MARK: - Duplicates

    func testCaseInsensitiveDuplicatesAreReported() {
        let a = snippet(":dup", title: "First")
        let b = snippet(":dup", title: "Second")
        let conflicts = SnippetStore.triggerConflicts(in: [group("General", [a, b])])

        let dupes = conflicts.filter { $0.kind == .duplicateTrigger }
        XCTAssertEqual(dupes.count, 1)
        XCTAssertEqual(dupes.first?.trigger, ":dup")
        XCTAssertEqual(Set(dupes.first?.snippetIDs ?? []), Set([a.id, b.id]))
    }

    func testDuplicatesAreFoundAcrossGroups() {
        let a = snippet(":sig")
        let b = snippet(":sig")
        let conflicts = SnippetStore.triggerConflicts(in: [
            group("Work", [a]),
            group("Home", [b]),
        ])
        let dupes = conflicts.filter { $0.kind == .duplicateTrigger }
        XCTAssertEqual(dupes.count, 1)
        XCTAssertEqual(Set(dupes.first?.groupNames ?? []), Set(["Work", "Home"]))
    }

    func testTwoCaseSensitiveSnippetsWithTheSameSpellingAreDuplicates() {
        let a = snippet(":Hi", caseSensitive: true)
        let b = snippet(":Hi", caseSensitive: true)
        let conflicts = SnippetStore.triggerConflicts(in: [group("General", [a, b])])

        let dupes = conflicts.filter { $0.kind == .duplicateTrigger }
        XCTAssertEqual(dupes.count, 1)
        XCTAssertEqual(dupes.first?.trigger, ":Hi", "Case-sensitive duplicates report the exact spelling")
        XCTAssertTrue(conflicts.allSatisfy { $0.kind != .caseShadow })
    }

    func testDifferentSpellingsOfACaseSensitiveTriggerDoNotCollide() {
        // Two case-sensitive snippets that fold together but never actually match the same
        // typed text: the matcher keys them on their exact spellings, so nothing is shadowed.
        let conflicts = SnippetStore.triggerConflicts(in: [
            group("General", [
                snippet(":Hi", caseSensitive: true),
                snippet(":hi", caseSensitive: true),
            ])
        ])
        XCTAssertTrue(
            conflicts.isEmpty,
            "Distinct case-sensitive spellings are not a conflict, got \(conflicts)"
        )
    }

    // MARK: - Case shadowing (the §1.9 headline)

    func testCaseShadowWhenACaseSensitiveAndACaseInsensitiveTriggerFoldTogether() {
        // Both persist to disk — `sanitize` never removed either, because its de-dup key was
        // case-sensitive — but `AbbreviationMatcher` folds on `lowercased()`, so typing `:Hi`
        // can only ever fire one of them.
        let sensitive = snippet(":Hi", title: "Formal", caseSensitive: true)
        let insensitive = snippet(":hi", title: "Casual", caseSensitive: false)
        let conflicts = SnippetStore.triggerConflicts(in: [
            group("Work", [sensitive]),
            group("Home", [insensitive]),
        ])

        let shadows = conflicts.filter { $0.kind == .caseShadow }
        XCTAssertEqual(shadows.count, 1, "Expected exactly one case-shadow report, got \(conflicts)")
        XCTAssertEqual(shadows.first?.trigger, ":hi", "Case shadow is reported on the folded key")
        XCTAssertEqual(Set(shadows.first?.snippetIDs ?? []), Set([sensitive.id, insensitive.id]))
        XCTAssertEqual(Set(shadows.first?.groupNames ?? []), Set(["Work", "Home"]))
    }

    func testCaseShadowIsReportedEvenWhenSpellingsAreIdentical() {
        let sensitive = snippet(":hi", caseSensitive: true)
        let insensitive = snippet(":hi", caseSensitive: false)
        let conflicts = SnippetStore.triggerConflicts(in: [group("General", [sensitive, insensitive])])
        XCTAssertTrue(conflicts.contains { $0.kind == .caseShadow })
    }

    // MARK: - Output shape

    func testResultsAreDeterministicallyOrdered() {
        let groups = [
            group("General", [
                snippet(":zeta"), snippet(":zeta"),
                snippet(":alpha"), snippet(":alpha"),
                snippet(""),
            ])
        ]
        let first = SnippetStore.triggerConflicts(in: groups)
        let second = SnippetStore.triggerConflicts(in: groups)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.map(\.trigger), first.map(\.trigger).sorted())
    }

    /// The store-level wrapper reads the live library.
    func testStoreInstanceReportsConflictsFromDisk() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DevTypeConflicts-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = SnippetStore(fileURL: dir.appendingPathComponent("snippets.json"))

        XCTAssertTrue(store.saveGroups([
            group("General", [snippet(":dup"), snippet(":dup"), snippet("")])
        ]).didSave)

        let conflicts = store.triggerConflicts()
        XCTAssertTrue(conflicts.contains { $0.kind == .duplicateTrigger && $0.trigger == ":dup" })
        XCTAssertTrue(conflicts.contains { $0.kind == .emptyTrigger })
    }

    // MARK: - Single-candidate detector

    private struct SeededGenerator: RandomNumberGenerator {
        private var state: UInt64

        init(seed: UInt64) {
            self.state = seed
        }

        mutating func next() -> UInt64 {
            state &+= 0x9E3779B97F4A7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
            z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
            return z ^ (z >> 31)
        }
    }

    private static func referenceTriggerConflict(
        for candidate: SnippetModel,
        excludingID: UUID?,
        in groups: [SnippetGroup]
    ) -> SnippetStore.TriggerConflict? {
        guard candidate.enabled,
              !candidate.isSecret,
              candidate.invocationMode != .searchOnly else { return nil }

        var probe = groups.map { group -> SnippetGroup in
            var copy = group
            copy.snippets.removeAll { snippet in
                snippet.id == candidate.id || (excludingID != nil && snippet.id == excludingID)
            }
            return copy
        }
        if let enabledIndex = probe.firstIndex(where: \.enabled) {
            probe[enabledIndex].snippets.append(candidate)
        } else {
            let name = probe.first?.name ?? SnippetDocument.defaultGroupName
            probe.append(SnippetGroup(name: name, enabled: true, snippets: [candidate]))
        }

        func priority(_ kind: SnippetStore.TriggerConflict.Kind) -> Int {
            switch kind {
            case .emptyTrigger: return 0
            case .duplicateTrigger: return 1
            case .caseShadow: return 2
            case .prefixShadow: return 3
            }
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

    func testSingleCandidateRespectsPriorityOrder() throws {
        let short = SnippetModel(title: "Short", triggerKeyword: "`s", replacementText: "x", isCaseSensitive: false)
        let dup = SnippetModel(title: "Dup", triggerKeyword: "`sig", replacementText: "x", isCaseSensitive: false)
        let caseOther = SnippetModel(title: "Case", triggerKeyword: "`SIG", replacementText: "x", isCaseSensitive: true)
        let long = SnippetModel(title: "Long", triggerKeyword: "`signature", replacementText: "x", isCaseSensitive: false)
        let groups = [group("General", [short, dup, caseOther, long])]

        let emptyCandidate = snippet("")
        let emptyConflict = try XCTUnwrap(SnippetStore.triggerConflict(for: emptyCandidate, in: groups))
        XCTAssertEqual(emptyConflict.kind, .emptyTrigger)

        let dupCandidate = snippet("`sig", caseSensitive: false)
        let dupConflict = try XCTUnwrap(SnippetStore.triggerConflict(for: dupCandidate, in: groups))
        XCTAssertEqual(dupConflict.kind, .duplicateTrigger)
        XCTAssertEqual(dupConflict.trigger, "`sig")

        let caseCandidate = snippet("`Sig", caseSensitive: true)
        let caseConflict = try XCTUnwrap(SnippetStore.triggerConflict(for: caseCandidate, in: groups))
        XCTAssertEqual(caseConflict.kind, .caseShadow)
        XCTAssertEqual(caseConflict.trigger, "`sig")
        XCTAssertEqual(Set(caseConflict.snippetIDs), Set([dup.id, caseOther.id, caseCandidate.id]))

        let prefixCandidate = snippet("`sign", caseSensitive: false)
        let prefixConflict = try XCTUnwrap(SnippetStore.triggerConflict(for: prefixCandidate, in: groups))
        XCTAssertEqual(prefixConflict.kind, .prefixShadow)
        // Three shadowers fire before `sign completes: `s, `sig and case-sensitive `SIG (the
        // candidate is case-insensitive, so typing `SIGN reaches it). Ties break the way
        // triggerConflicts(in:) orders its output, by trigger, and "`SIG" < "`s" < "`sig".
        XCTAssertEqual(prefixConflict.trigger, "`SIG")
        XCTAssertTrue(prefixConflict.blockedTriggers.contains("`sign"))
        var library = groups
        library[0].snippets.append(prefixCandidate)
        let whole = SnippetStore.triggerConflicts(in: library).first { $0.snippetIDs.contains(prefixCandidate.id) }
        XCTAssertEqual(whole?.kind, prefixConflict.kind)
        XCTAssertEqual(whole?.trigger, prefixConflict.trigger)
    }

    func testSingleCandidatePrefixShadowPopulatesAllBlockedTriggersAndBreaksTiesLexicographically() throws {
        let shadower = SnippetModel(title: "Short", triggerKeyword: "`sig", replacementText: "x", isCaseSensitive: false)
        let sibling = SnippetModel(title: "Sibling", triggerKeyword: "`signal", replacementText: "x", isCaseSensitive: false)
        let groups = [group("General", [shadower, sibling])]

        let candidate = snippet("`signature")
        let conflict = try XCTUnwrap(SnippetStore.triggerConflict(for: candidate, in: groups))
        XCTAssertEqual(conflict.kind, .prefixShadow)
        XCTAssertEqual(conflict.trigger, "`sig")
        XCTAssertEqual(conflict.snippetIDs, [shadower.id, sibling.id, candidate.id])
        XCTAssertEqual(conflict.blockedTriggers, ["`signal", "`signature"])

        // Lexicographic tie-breaking when candidate is shadowed by a lowercase trigger (`s)
        // AND shadows a longer trigger (`sigma): uppercase "`SIG" < "`s".
        let lowerShort = SnippetModel(title: "Lower", triggerKeyword: "`s", replacementText: "x", isCaseSensitive: false)
        let longer = SnippetModel(title: "Longer", triggerKeyword: "`sigma", replacementText: "x", isCaseSensitive: false)
        let upperCandidate = snippet("`SIG", caseSensitive: false)
        let upperConflict = try XCTUnwrap(
            SnippetStore.triggerConflict(for: upperCandidate, in: [group("General", [lowerShort, longer])])
        )
        XCTAssertEqual(upperConflict.kind, .prefixShadow)
        XCTAssertEqual(upperConflict.trigger, "`SIG")
        XCTAssertEqual(upperConflict.snippetIDs, [upperCandidate.id, longer.id])
        XCTAssertEqual(upperConflict.blockedTriggers, ["`sigma"])
    }

    func testSingleCandidateSkipsDisabledGroupsDisabledSnippetsSecretsAndExcludedIDs() {
        let disabledSnippet = SnippetModel(
            title: "Disabled",
            triggerKeyword: ":dup",
            replacementText: "x",
            enabled: false
        )
        let secretSnippet = SnippetModel(
            title: "Secret",
            triggerKeyword: ":dup",
            replacementText: "",
            isSecret: true
        )
        let disabledGroupSnippet = snippet(":dup")
        let excludedSnippet = snippet(":dup")
        let groups = [
            SnippetGroup(name: "DisabledGroup", enabled: false, snippets: [disabledGroupSnippet]),
            SnippetGroup(name: "Active", enabled: true, snippets: [disabledSnippet, secretSnippet, excludedSnippet]),
        ]

        XCTAssertNil(
            SnippetStore.triggerConflict(
                for: snippet(":dup"),
                excludingID: excludedSnippet.id,
                in: groups
            )
        )
        XCTAssertNil(
            SnippetStore.triggerConflict(
                for: excludedSnippet,
                excludingID: nil,
                in: groups
            )
        )
        XCTAssertNil(
            SnippetStore.triggerConflict(
                for: SnippetModel(title: "Off", triggerKeyword: ":dup", replacementText: "x", enabled: false),
                in: [group("Active", [snippet(":dup")])]
            )
        )
        XCTAssertNil(
            SnippetStore.triggerConflict(
                for: SnippetModel(title: "Sec", triggerKeyword: ":dup", replacementText: "", isSecret: true),
                in: [group("Active", [snippet(":dup")])]
            )
        )
    }

    func testSingleCandidateMatchesWholeLibraryAcrossRandomizedLibraries() {
        var rng = SeededGenerator(seed: 0xDE77_0001)
        let triggerPool = [
            "",
            "`s", "`S", "`si", "`Si", "`sig", "`Sig", "`SIG", "`sign", "`signal", "`Signature", "`signoff",
            ":a", ":A", ":ab", ":Ab", ":abc",
            "sig", "Sig", "signature", "signoff",
            ";x", ";xy", ";xyz",
        ]

        for iteration in 0..<120 {
            let groupCount = Int.random(in: 0...4, using: &rng)
            var groups: [SnippetGroup] = []
            var allSnippets: [SnippetModel] = []
            for g in 0..<groupCount {
                let snippetCount = Int.random(in: 0...10, using: &rng)
                var snippets: [SnippetModel] = []
                for s in 0..<snippetCount {
                    let trigger = triggerPool.randomElement(using: &rng)!
                    let isSecret = Int.random(in: 0..<12, using: &rng) == 0
                    let item = SnippetModel(
                        title: "G\(g)S\(s)",
                        triggerKeyword: trigger,
                        replacementText: isSecret ? "" : "body",
                        isCaseSensitive: Bool.random(using: &rng),
                        requireWordBoundary: Bool.random(using: &rng),
                        enabled: Int.random(in: 0..<6, using: &rng) != 0,
                        isSecret: isSecret
                    )
                    snippets.append(item)
                    allSnippets.append(item)
                }
                let groupEnabled = Int.random(in: 0..<5, using: &rng) != 0
                groups.append(SnippetGroup(name: "Group\(g)", enabled: groupEnabled, snippets: snippets))
            }

            let excludingID: UUID? = (Bool.random(using: &rng) && !allSnippets.isEmpty)
                ? allSnippets.randomElement(using: &rng)?.id
                : nil
            let candidateID = excludingID ?? UUID()
            let candidateIsSecret = Int.random(in: 0..<15, using: &rng) == 0
            let candidate = SnippetModel(
                id: candidateID,
                title: "Candidate",
                triggerKeyword: triggerPool.randomElement(using: &rng)!,
                replacementText: candidateIsSecret ? "" : "body",
                isCaseSensitive: Bool.random(using: &rng),
                requireWordBoundary: Bool.random(using: &rng),
                enabled: Int.random(in: 0..<10, using: &rng) != 0,
                isSecret: candidateIsSecret
            )

            let expected = Self.referenceTriggerConflict(
                for: candidate,
                excludingID: excludingID,
                in: groups
            )
            let actual = SnippetStore.triggerConflict(
                for: candidate,
                excludingID: excludingID,
                in: groups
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
            XCTAssertEqual(
                actual.map { Set($0.groupNames) },
                expected.map { Set($0.groupNames) },
                "groupNames mismatch at iteration \(iteration)"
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

    func testAlgorithmicSingleCandidateConflictBeatsWholeLibraryScan() {
        let snippets = (0..<500).map { index in
            SnippetModel(
                title: "Snippet \(index)",
                triggerKeyword: ";trigger\(index)",
                replacementText: "Replacement \(index)",
                isCaseSensitive: false,
                requireWordBoundary: true
            )
        }
        let groups = [SnippetGroup(name: "All", snippets: snippets)]
        let candidate = SnippetModel(
            title: "Draft",
            triggerKeyword: ";newtrigger",
            replacementText: "Draft"
        )

        let (singleMs, wholeMs) = BenchmarkGate.interleavedThreadCPU(
            warmup: 1,
            rounds: 5,
            {
                _ = SnippetStore.triggerConflict(for: candidate, excludingID: nil, in: groups)
            },
            {
                var probe = groups
                probe[0].snippets.append(candidate)
                _ = SnippetStore.triggerConflicts(in: probe).first { $0.snippetIDs.contains(candidate.id) }
            }
        )

        XCTAssertLessThan(
            singleMs,
            wholeMs,
            "Single-candidate conflict check (\(singleMs) ms) must beat whole-library scan (\(wholeMs) ms)"
        )
    }

    func testSearchOnlySnippetsProduceNoTriggerConflictsEvenWithEmptyOrCollidingTriggers() {
        let active = SnippetModel(title: "Active", triggerKeyword: ";sig", replacementText: "Active body")
        let emptySearchOnly = SnippetModel(
            title: "Search Only Empty",
            triggerKeyword: "",
            replacementText: "Search only body",
            invocationMode: .searchOnly
        )
        let collidingSearchOnly = SnippetModel(
            title: "Search Only Colliding",
            triggerKeyword: ";sig",
            replacementText: "Search only dormant trigger",
            invocationMode: .searchOnly
        )
        let groups = [group("General", [active, emptySearchOnly, collidingSearchOnly])]

        XCTAssertTrue(SnippetStore.triggerConflicts(in: groups).isEmpty)
        XCTAssertNil(SnippetStore.triggerConflict(for: emptySearchOnly, in: groups))
        XCTAssertNil(SnippetStore.triggerConflict(for: collidingSearchOnly, in: groups))
        XCTAssertNil(SnippetStore.triggerConflict(for: active, excludingID: active.id, in: groups))
    }

    func testBlankTypedSnippetWithImpossibleAppScopeIsExcludedFromEmptyTriggerConflicts() {
        var impossible = snippet("", title: "Impossible Scope")
        impossible.includeApps = ["com.example.App"]
        impossible.excludeApps = ["com.example.App"]
        let groups = [group("General", [impossible])]

        XCTAssertTrue(SnippetStore.triggerConflicts(in: groups).isEmpty)
        XCTAssertNil(SnippetStore.triggerConflict(for: impossible, in: groups))
    }
}
