import Foundation

/// UserDefaults persistence for opt-in `AutoCorrectionEvaluator` rules and per-app exclusions.
///
/// Both rules default to `false` (strictly opt-in), and terminal/IDE bundle IDs default to
/// excluded so auto-correction never silently modifies code or shell commands.
public enum AutoCorrectionPreferences {
    public static let fixDoubleInitialCapitalsKey = "devtype.autocorrect.doubleInitialCapitals"
    public static let capitalizeSentenceStartsKey = "devtype.autocorrect.capitalizeSentenceStarts"
    public static let excludedBundleIDsKey = "devtype.autocorrect.excludedBundleIDs"

    public static func isFixDoubleInitialCapitalsEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: fixDoubleInitialCapitalsKey)
    }

    public static func setFixDoubleInitialCapitalsEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: fixDoubleInitialCapitalsKey)
    }

    public static func isCapitalizeSentenceStartsEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: capitalizeSentenceStartsKey)
    }

    public static func setCapitalizeSentenceStartsEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: capitalizeSentenceStartsKey)
    }

    public static func excludedBundleIDs(defaults: UserDefaults = .standard) -> [String] {
        guard let stored = defaults.stringArray(forKey: excludedBundleIDsKey) else {
            return AutoCorrectionRuleSet.defaultExcludedBundleIDs.sorted()
        }
        return normalize(stored)
    }

    public static func setExcludedBundleIDs(_ bundleIDs: [String], defaults: UserDefaults = .standard) {
        defaults.set(normalize(bundleIDs), forKey: excludedBundleIDsKey)
    }

    @discardableResult
    public static func addExcludedBundleID(_ bundleID: String, defaults: UserDefaults = .standard) -> Bool {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return false }
        var current = Set(excludedBundleIDs(defaults: defaults))
        let inserted = current.insert(trimmed).inserted
        if inserted {
            defaults.set(current.sorted(), forKey: excludedBundleIDsKey)
        }
        return inserted
    }

    @discardableResult
    public static func removeExcludedBundleID(_ bundleID: String, defaults: UserDefaults = .standard) -> Bool {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return false }
        var current = Set(excludedBundleIDs(defaults: defaults))
        let removed = current.remove(trimmed) != nil
        if removed {
            defaults.set(current.sorted(), forKey: excludedBundleIDsKey)
        }
        return removed
    }

    public static func resetExcludedBundleIDsToDefaults(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: excludedBundleIDsKey)
    }

    public static func currentRuleSet(defaults: UserDefaults = .standard) -> AutoCorrectionRuleSet {
        AutoCorrectionRuleSet(
            fixDoubleInitialCapitals: isFixDoubleInitialCapitalsEnabled(defaults: defaults),
            capitalizeSentenceStarts: isCapitalizeSentenceStartsEnabled(defaults: defaults),
            excludedBundleIDs: Set(excludedBundleIDs(defaults: defaults))
        )
    }

    private static func normalize(_ rawValues: [String]) -> [String] {
        let cleaned = Set(
            rawValues.compactMap { raw -> String? in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return trimmed.isEmpty ? nil : trimmed
            }
        )
        return cleaned.sorted()
    }
}
