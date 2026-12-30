import Foundation

/// Shared pre-flight validation, branch-aware filtering, and asynchronous execution coordinator
/// for `%shell:%`, `%script:%`, `{{shell:}}`, and `{{script:}}` macros across all delivery
/// surfaces (typed expansion, Inline Search, and menu bar copy).
///
/// Centralizing policy checks here guarantees that every surface enforces identical rules for:
/// - nested-snippet executable refusal (`.refusedNestedExecutable`)
/// - secret snippet blocking (`snippet.isSecret`)
/// - global opt-in (`ScriptMacroPreferences.isEnabled`)
/// - per-snippet SHA-256 trust approval (`ScriptTrustLedger.isApproved`)
/// - optional live Secure Event Input blocking
/// - branch-aware command and `DEVTYPE_FILL_*` input filtering
/// - off-main async execution via `ScriptMacroRunner.resolveAllAsync`
public struct ScriptMacroExecutionCoordinator: @unchecked Sendable {
    public typealias CommandExecutor = @Sendable (
        _ commands: [ScriptCommandDescriptor],
        _ timeout: TimeInterval,
        _ fillInputs: [String: String],
        _ completion: @escaping @Sendable (Result<[ScriptCommandDescriptor: String], ScriptExecutionFailure>) -> Void
    ) -> Void

    /// Policy or runtime failure produced while planning or running script macros.
    public enum Failure: Error, Equatable, Sendable {
        case refusedNestedExecutable
        case blockedInSecretSnippet
        case disabledGlobally
        case unapproved
        case blockedBySecureInput
        case executionFailed(ScriptExecutionFailure)

        public var toastTitleKey: String {
            switch self {
            case .refusedNestedExecutable, .blockedInSecretSnippet, .blockedBySecureInput:
                return "script.toast.blocked.title"
            case .disabledGlobally:
                return "script.toast.disabled.title"
            case .unapproved:
                return "script.toast.unapproved.title"
            case .executionFailed(let failure):
                switch failure {
                case .disabledGlobally:
                    return "script.toast.disabled.title"
                case .blockedInSecretSnippet, .blockedBySecureInput:
                    return "script.toast.blocked.title"
                case .unapproved:
                    return "script.toast.unapproved.title"
                case .emptyCommand, .spawnFailed, .timedOut, .nonZeroExit,
                     .outputTooLarge, .inputTooLarge, .invalidUTF8:
                    return "script.toast.failed.title"
                }
            }
        }

        public var messageKey: String {
            switch self {
            case .refusedNestedExecutable:
                return "script.error.nested"
            case .blockedInSecretSnippet:
                return "script.error.secretBlocked"
            case .disabledGlobally:
                return "script.error.disabled"
            case .unapproved:
                return "script.error.unapproved"
            case .blockedBySecureInput:
                return "script.error.secureInput"
            case .executionFailed(let failure):
                return failure.localizationKey
            }
        }

        public var diagnosticReason: String {
            switch self {
            case .refusedNestedExecutable:
                return "Shell/script macro comes from a nested snippet"
            case .blockedInSecretSnippet:
                return "Shell/script macros are blocked in secret snippets"
            case .disabledGlobally:
                return "Shell/script macros are disabled in Preferences"
            case .unapproved:
                return "Shell/script macro requires approval"
            case .blockedBySecureInput:
                return AXContextChecker.secureInputActiveReason
            case .executionFailed(let failure):
                return failure.localizationKey
            }
        }

        public func localizedToastMessage(loc: LocalizationManager = .shared) -> String {
            "\(loc.s(toastTitleKey)): \(loc.s(messageKey))"
        }
    }

    /// Result of pre-flight validation before any Fill-In panel or subprocess is started.
    public struct PreparedPlan: Equatable, Sendable {
        public let nestedResolved: String
        public let approvedCommands: [ScriptCommandDescriptor]

        public var hasExecutableCommands: Bool {
            !approvedCommands.isEmpty
        }

        public init(nestedResolved: String, approvedCommands: [ScriptCommandDescriptor]) {
            self.nestedResolved = nestedResolved
            self.approvedCommands = approvedCommands
        }
    }

    /// Active-branch commands and visible fill-in inputs selected for execution.
    public struct ActiveExecution: Equatable, Sendable {
        public let commands: [ScriptCommandDescriptor]
        public let fillInputs: [String: String]

        public var isEmpty: Bool {
            commands.isEmpty
        }

        public init(commands: [ScriptCommandDescriptor], fillInputs: [String: String]) {
            self.commands = commands
            self.fillInputs = fillInputs
        }
    }

    public static let shared = ScriptMacroExecutionCoordinator()

    public let trustLedger: ScriptTrustLedger
    public let defaults: UserDefaults
    public let isSecureInputActive: @Sendable () -> Bool
    public let commandExecutor: CommandExecutor

    public init(
        trustLedger: ScriptTrustLedger = .shared,
        defaults: UserDefaults = .standard,
        isSecureInputActive: @escaping @Sendable () -> Bool = {
            AXContextChecker.isSecureEventInputEnabledLive()
        },
        commandExecutor: @escaping CommandExecutor = ScriptMacroExecutionCoordinator.defaultCommandExecutor
    ) {
        self.trustLedger = trustLedger
        self.defaults = defaults
        self.isSecureInputActive = isSecureInputActive
        self.commandExecutor = commandExecutor
    }

    public static func defaultCommandExecutor(
        commands: [ScriptCommandDescriptor],
        timeout: TimeInterval,
        fillInputs: [String: String],
        completion: @escaping @Sendable (Result<[ScriptCommandDescriptor: String], ScriptExecutionFailure>) -> Void
    ) {
        ScriptMacroRunner.resolveAllAsync(
            commands: commands,
            timeout: timeout,
            fillInputs: fillInputs,
            completion: completion
        )
    }

    /// Resolves nested snippets, builds `ScriptMacroExtractor.executionPlan`, and validates
    /// secret blocking, global opt-in, trust ledger approval, and optional live Secure Input.
    public func prepare(
        snippet: SnippetModel,
        lookup: (String) -> String?,
        checkSecureInput: Bool = false
    ) -> Result<PreparedPlan, Failure> {
        let nestedResolved = NestedSnippetResolver.resolve(snippet.replacementText, lookup: lookup)
        return prepare(
            snippet: snippet,
            nestedResolved: nestedResolved,
            checkSecureInput: checkSecureInput
        )
    }

    /// Validates an already nested-resolved template. Used by callers (such as `EventTapEngine`)
    /// that inspect `nestedResolved` for selection, clipboard, or browser URL references.
    public func prepare(
        snippet: SnippetModel,
        nestedResolved: String,
        checkSecureInput: Bool = false
    ) -> Result<PreparedPlan, Failure> {
        let commands: [ScriptCommandDescriptor]
        switch ScriptMacroExtractor.executionPlan(
            ownContent: snippet.replacementText,
            nestedResolved: nestedResolved
        ) {
        case .none:
            return .success(PreparedPlan(nestedResolved: nestedResolved, approvedCommands: []))
        case .run(let extracted):
            commands = extracted
        case .refusedNestedExecutable:
            return .failure(.refusedNestedExecutable)
        }

        if snippet.isSecret {
            return .failure(.blockedInSecretSnippet)
        }
        guard ScriptMacroPreferences.isEnabled(defaults: defaults) else {
            return .failure(.disabledGlobally)
        }
        guard let hash = ScriptMacroExtractor.contentHash(for: commands),
              trustLedger.isApproved(snippetID: snippet.id, contentHash: hash) else {
            return .failure(.unapproved)
        }
        if checkSecureInput, isSecureInputActive() {
            return .failure(.blockedBySecureInput)
        }
        return .success(PreparedPlan(nestedResolved: nestedResolved, approvedCommands: commands))
    }

    /// Filters upfront-approved script commands to only those inside active conditional branches
    /// and enabled `%fillpart:` sections for `fillValues`, paired with only the active visible
    /// fill-in inputs. Commands in unselected branches are never spawned.
    public static func activeExecution(
        for content: String,
        approvedCommands: [ScriptCommandDescriptor],
        fillValues: [Int: String]
    ) -> ActiveExecution {
        guard !approvedCommands.isEmpty else {
            return ActiveExecution(commands: [], fillInputs: [:])
        }
        let approvedSet = Set(approvedCommands)
        let tokens = MacroParser.parse(content)
        let activeCommands = MacroParser.activeScriptCommands(in: tokens, fillValues: fillValues)
            .filter { approvedSet.contains($0) }
        guard !activeCommands.isEmpty else {
            return ActiveExecution(commands: [], fillInputs: [:])
        }
        let activeInputs = MacroParser.activeFillInputs(in: tokens, fillValues: fillValues)
        return ActiveExecution(commands: activeCommands, fillInputs: activeInputs)
    }

    public func activeExecution(
        for plan: PreparedPlan,
        fillValues: [Int: String]
    ) -> ActiveExecution {
        Self.activeExecution(
            for: plan.nestedResolved,
            approvedCommands: plan.approvedCommands,
            fillValues: fillValues
        )
    }

    /// Returns a copy of `baseEnvironment` with `scriptResolver` populated from pre-resolved
    /// command outputs. Any command missing from `resolvedOutputs` fails closed with `.unapproved`.
    public static func environment(
        from baseEnvironment: MacroEnvironment,
        resolvedOutputs: [ScriptCommandDescriptor: String]
    ) -> MacroEnvironment {
        var outputByKey: [String: String] = [:]
        outputByKey.reserveCapacity(resolvedOutputs.count)
        for (descriptor, value) in resolvedOutputs {
            outputByKey["\(descriptor.kind.rawValue)\u{0}\(descriptor.command)"] = value
        }

        var scriptEnv = baseEnvironment
        scriptEnv.scriptResolver = { kind, command in
            let key = "\(kind.rawValue)\u{0}\(command)"
            guard let output = outputByKey[key] else {
                return .failure(.unapproved)
            }
            return .success(output)
        }
        return scriptEnv
    }

    /// Executes the active approved commands for `plan` and `fillValues` asynchronously off the
    /// calling thread using `ScriptMacroPreferences.timeout(defaults:)`, then returns a
    /// `MacroEnvironment` carrying the pre-resolved `scriptResolver` closure.
    ///
    /// When `plan` has no active commands for `fillValues` (for example, a conditional branch
    /// without scripts was selected), completes immediately with `baseEnvironment` without
    /// spawning any subprocess.
    public func execute(
        plan: PreparedPlan,
        fillValues: [Int: String] = [:],
        baseEnvironment: MacroEnvironment = .default,
        checkSecureInput: Bool = false,
        completion: @escaping (Result<MacroEnvironment, Failure>) -> Void
    ) {
        let active = activeExecution(for: plan, fillValues: fillValues)
        guard !active.isEmpty else {
            completion(.success(baseEnvironment))
            return
        }
        if checkSecureInput, isSecureInputActive() {
            completion(.failure(.blockedBySecureInput))
            return
        }

        let timeout = ScriptMacroPreferences.timeout(defaults: defaults)
        let secureCheck = isSecureInputActive
        commandExecutor(active.commands, timeout, active.fillInputs) { result in
            switch result {
            case .failure(let failure):
                completion(.failure(.executionFailed(failure)))
            case .success(let outputs):
                if checkSecureInput, secureCheck() {
                    completion(.failure(.blockedBySecureInput))
                    return
                }
                let resolvedEnv = Self.environment(
                    from: baseEnvironment,
                    resolvedOutputs: outputs
                )
                completion(.success(resolvedEnv))
            }
        }
    }
}
