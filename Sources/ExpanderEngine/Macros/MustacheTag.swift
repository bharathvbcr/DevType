import Foundation

/// Non-executing classification for a parsed Mustache `{{...}}` tag body.
///
/// Adding a new case here forces both `DynamicTemplateEngine` (live expansion) and
/// `SpeechMacroRenderer` (side-effect-free speech playback) to handle it at compile time.
public enum MustacheTag: Equatable, Sendable {
    case cursor
    case clipboard
    case selection
    case date(spec: String?)
    case time
    case calc(expression: String?)
    case uuid(spec: String?)
    case random(spec: String?)
    case counter(name: String, step: Int)
    case transform(TextCaseTransform, innerRange: NSRange)
    case transformChain([TextCaseTransform], innerRange: NSRange)
    case shell(command: String?)
    case script(command: String?)
    case snippet(abbreviation: String)
    case capture(name: String)
    case url(spec: String?)
    case app
    case appID
    case window
    case user
    case username
    case unknown(name: String, spec: String?)
}

/// Pure, side-effect-free parser that classifies a Mustache tag body into a `MustacheTag`.
public enum MustacheTagParser {
    /// Extracts the tag command name (the prefix before the first `:`, or the entire body).
    public static func commandName(in body: String) -> String {
        if let colon = body.firstIndex(of: ":") {
            return String(body[..<colon])
        }
        return body
    }

    /// Parses a Mustache tag body (the text between `{{` and `}}`) into a `MustacheTag`.
    ///
    /// - Parameters:
    ///   - body: Substring inside `{{...}}`.
    ///   - bodyRange: UTF-16 range of `body` inside the enclosing `MacroDocument` (used to compute
    ///     `innerRange` for `.transform` tags). Defaults to `NSRange(location: 0, length: body.utf16.count)`.
    ///   - captureNames: Active regex capture names that take precedence over non-`cursor` bare tags.
    public static func parse(
        body: String,
        bodyRange: NSRange? = nil,
        captureNames: Set<String> = []
    ) -> MustacheTag {
        let resolvedBodyRange = bodyRange ?? NSRange(location: 0, length: body.utf16.count)
        let colon = body.firstIndex(of: ":")
        let name = colon.map { String(body[..<$0]) } ?? body
        let spec = colon.map { String(body[body.index(after: $0)...]) }

        if spec != nil, let transforms = TextCaseTransform.chain(named: name) {
            let offset = name.utf16.count + 1
            let innerRange = NSRange(
                location: resolvedBodyRange.location + offset,
                length: resolvedBodyRange.length - offset
            )
            if transforms.count == 1 {
                return .transform(transforms[0], innerRange: innerRange)
            }
            return .transformChain(transforms, innerRange: innerRange)
        }

        if spec == nil, name != "cursor", captureNames.contains(name) {
            return .capture(name: name)
        }

        switch name {
        case "cursor" where spec == nil:
            return .cursor
        case "clipboard" where spec == nil:
            return .clipboard
        case "selection" where spec == nil:
            return .selection
        case "date":
            return .date(spec: spec)
        case "time" where spec == nil:
            return .time
        case "calc":
            return .calc(expression: spec)
        case "uuid":
            return .uuid(spec: spec)
        case "random":
            return .random(spec: spec)
        case "counter":
            let parsed = MacroCounterSpec.parse(spec ?? "")
            return .counter(name: parsed.name, step: parsed.step)
        case "shell":
            return .shell(command: spec)
        case "script":
            return .script(command: spec)
        case "snippet":
            if let spec, !spec.isEmpty {
                return .snippet(abbreviation: spec)
            }
            return .unknown(name: name, spec: spec)
        case "url":
            if let spec {
                let normalized = spec.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if normalized == "host" || normalized == "path" {
                    return .url(spec: normalized)
                }
                return .unknown(name: name, spec: spec)
            }
            return .url(spec: nil)
        case "app" where spec == nil:
            return .app
        case "app_id" where spec == nil:
            return .appID
        case "window" where spec == nil:
            return .window
        case "user" where spec == nil:
            return .user
        case "username" where spec == nil:
            return .username
        default:
            return .unknown(name: name, spec: spec)
        }
    }
}

/// Outcome of evaluating one parsed `MustacheTag` inside a `MacroDocument`.
enum MustacheTagEvaluation {
    /// Leave the tag untouched as literal text in the document.
    case unchanged
    /// Replace the tag with `document`, optionally mapping interior cursor anchors.
    case replace(MacroDocument, mapsInteriorCursors: Bool = false)
    /// Abort rendering with a typed failure.
    case fail(MacroRenderFailure)
}

/// Evaluation policy for parsed `MustacheTag` nodes inside a `MacroDocument`.
protocol MustacheTagEvaluator {
    /// Locale used for pending `%case:...%` document transforms.
    var locale: Locale { get }
    /// Regex capture names recognized as `.capture(name:)` tags during parsing.
    var captureNames: Set<String> { get }

    func evaluate(
        _ tag: MustacheTag,
        in document: MacroDocument,
        occurrence: Int
    ) -> MustacheTagEvaluation
}

extension MustacheTagEvaluator {
    var captureNames: Set<String> { [] }
}
