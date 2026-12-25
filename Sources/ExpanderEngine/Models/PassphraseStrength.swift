import Foundation

/// A rough verdict on a new passphrase, used only to advise. It never blocks one that meets the
/// minimum length: refusing a passphrase someone has already chosen teaches them to add "1!".
///
/// Length is what protects an exported vault against offline guessing, so length and separate
/// words count here, not character classes. Nothing about the passphrase is stored or logged.
public enum PassphraseStrength: Equatable, Sendable {
    /// Below the minimum, or nothing but spaces.
    case tooShort
    case weak
    case fair
    case strong

    private static let strongLength = 16
    private static let fairLength = 10
    private static let strongWordCount = 4

    /// Runs are collapsed first, so "aaaaaaaaaaaaaaaa" is judged as the couple of characters it is.
    public static func evaluate(_ passphrase: String, minimumLength: Int) -> PassphraseStrength {
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard passphrase.count >= minimumLength, !trimmed.isEmpty else { return .tooShort }

        let folded = trimmed.lowercased()
        // What is left once well-known passwords are taken out: "password123" is only "123".
        let remainder = commonPasswords.reduce(folded) { $0.replacingOccurrences(of: $1, with: "") }
        if remainder != folded, effectiveLength(of: remainder) < 6 { return .weak }

        let length = effectiveLength(of: folded)
        let words = Set(
            folded.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        ).filter { $0.count > 1 && effectiveLength(of: $0) > 1 }
        if length >= strongLength || (words.count >= strongWordCount && length >= fairLength) {
            return .strong
        }
        return length >= fairLength ? .fair : .weak
    }

    /// Character count with repeated ("aaa") and sequential ("abc", "321") runs collapsed.
    static func effectiveLength(of text: String) -> Int {
        var count = 0
        var previous: Int?
        var previousStep: Int?
        for scalar in text.unicodeScalars {
            let value = Int(scalar.value)
            defer { previous = value }
            guard let last = previous else {
                count += 1
                continue
            }
            let step = value - last
            let continuesRun = step == 0 || (abs(step) == 1 && step == previousStep)
            previousStep = step
            if !continuesRun { count += 1 }
        }
        return count
    }

    /// Only passwords and keyboard walks that top every leaked list. Longest first, so removing a
    /// short one cannot break up a longer one.
    private static let commonPasswords = [
        "qwertyuiop", "1q2w3e4r5t", "1qaz2wsx", "password", "passw0rd", "p@ssword", "p@ssw0rd",
        "passphrase", "iloveyou", "football", "baseball", "sunshine", "princess", "starwars",
        "trustno1", "asdfghjkl", "superman", "welcome", "qwerty", "letmein", "changeme",
        "monkey", "dragon", "master", "shadow", "secret", "admin", "login"
    ].sorted { $0.count > $1.count }
}
