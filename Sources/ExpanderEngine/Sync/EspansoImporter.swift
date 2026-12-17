import Foundation

/// Imports Espanso matches into DevType snippet groups.
/// Supports static matches, `image_path` snippets, `form:` / `form_fields:` fill-ins,
/// local `vars:`, cross-file `global_vars:`, and `type: match` references.
/// Shell/script variables, HTML, and regex triggers are skipped and recorded in diagnostics.
public enum EspansoImporter {

    public struct ImportResult {
        public var groups: [SnippetGroup]
        public var snippetCount: Int
        /// Matches imported as image snippets (`image_path`).
        public var imageCount: Int
        public var skippedVars: Int
        public var skippedForm: Int
        public var skippedHtml: Int
        public var skippedMarkdown: Int
        public var skippedImage: Int
        public var skippedRegex: Int
        public var skippedEmptyTrigger: Int
        public var sourcePath: String
        /// §3.8: `markdown:` matches imported as their literal Markdown source.
        public var markdownAsPlainCount: Int = 0
        /// Enhancement plan 1.4: `propagate_case` matches whose `uppercase_style` is `capitalize`
        /// or `capitalize_words` — imported with the default (`uppercase`) shapes instead.
        public var uppercaseStyleNotAdaptedCount: Int = 0
        /// §3.8: matches scoped with `apps:` / `exclude_apps:` mapped onto
        /// `SnippetModel.includeApps` / `excludeApps`.
        public var appScopedCount: Int = 0
        /// Items refused at the size boundary (`SnippetImporter.SnippetImportLimits`).
        public var skippedOversized: Int = 0
        /// §hardening: `imports:` entries refused because they pointed outside the
        /// importing file's directory (absolute paths, `..` escapes) or lacked a
        /// `.yml`/`.yaml` extension. Untrusted configs must not read arbitrary files.
        public var skippedUnsafeImports: Int = 0
        /// §robustness: files reached via `imports:` whose YAML failed to parse. The
        /// batch continues with the remaining imports; a broken top-level entry file
        /// still fails the import outright.
        public var skippedParseFailed: Int = 0
        /// Imported snippets containing `shell` / `script` macros that require explicit approval.
        public var executableCount: Int = 0
        /// Structured per-item diagnostics for the preview workbench and migration report.
        public var diagnostics: [SnippetImporter.ImportDiagnostic] = []
        /// Structured app-specific configuration rules parsed from `config/*.yml`.
        public var appRuleProposals: [SnippetImporter.AppRuleProposal] = []
        /// Validated in-memory payloads. Kept internal so callers can only
        /// receive persistent references after the canonical promotion step.
        internal var stagedAttachments: [SnippetImporter.StagedAttachment] = []

        public var totalSkipped: Int {
            skippedVars + skippedForm + skippedHtml + skippedMarkdown
                + skippedImage + skippedRegex + skippedEmptyTrigger
                + skippedOversized
                + skippedUnsafeImports + skippedParseFailed
        }
    }

    public enum ImportError: LocalizedError {
        case pathNotFound(String)
        case noMatchFiles(String)
        case parseFailed(String, String)

        public var errorDescription: String? {
            switch self {
            case .pathNotFound(let p): return "Path not found: \(p)"
            case .noMatchFiles(let p): return "No Espanso match files found in: \(p)"
            case .parseFailed(let p, let detail): return "Failed to parse \(p): \(detail)"
            }
        }
    }

    // MARK: - Detection

    public static func detectConfigRoots() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidates: [URL] = [
            home.appendingPathComponent("Library/Application Support/espanso"),
            home.appendingPathComponent(".config/espanso"),
        ]
        return candidates.filter { url in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
        }
    }

    // MARK: - Import entry

    /// Import from an espanso root, `match/` folder, package directory, or single `.yml`/`.yaml`.
    /// `imageStore` receives copied `image_path` payloads (injectable for tests).
    public static func importFrom(
        _ url: URL,
        imageStore: ImageAttachmentStore = .shared,
        limits: SnippetImporter.ResourceLimits = .production
    ) throws -> ImportResult {
        let budget = SnippetImporter.ResourceBudget(limits: limits)
        var result = try importFrom(
            url,
            imageStore: imageStore,
            budget: budget,
            stageAttachments: true
        )
        let promoted = try SnippetImporter.materializeAttachments(
            in: result.groups,
            attachments: result.stagedAttachments,
            imageStore: imageStore
        )
        result.groups = promoted.groups
        result.stagedAttachments = []
        return result
    }

    internal static func importFrom(
        _ url: URL,
        imageStore: ImageAttachmentStore,
        budget: SnippetImporter.ResourceBudget,
        stageAttachments: Bool
    ) throws -> ImportResult {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
            throw ImportError.pathNotFound(url.path)
        }

        var accumulator = Accumulator(
            sourcePath: url.path,
            budget: budget,
            imageStore: imageStore
        )

        if !isDir.boolValue {
            guard isYAMLFile(url) else {
                throw ImportError.noMatchFiles(url.path)
            }
            try processFile(url, groupName: makeGroupName(for: url, packageRoot: nil), forceInclude: true, imageStore: imageStore, into: &accumulator)
            try processCollectedMatches(imageStore: imageStore, into: &accumulator)
            return try finish(accumulator, stageAttachments: stageAttachments)
        }

        // Package directory (has package.yml / _manifest.yml, or looks like a package tree).
        if looksLikePackageDirectory(url) {
            try importPackageDirectory(url, imageStore: imageStore, into: &accumulator)
            try processCollectedMatches(imageStore: imageStore, into: &accumulator)
            return try finish(accumulator, stageAttachments: stageAttachments)
        }

        // Espanso root → import match/ and config/
        let matchDir = url.appendingPathComponent("match", isDirectory: true)
        if fm.fileExists(atPath: matchDir.path) {
            try importMatchDirectory(matchDir, espansoRoot: url, imageStore: imageStore, into: &accumulator)
            return try finish(accumulator, stageAttachments: stageAttachments)
        }

        // Already a match/ folder (or any folder of YAML match sets).
        try importMatchDirectory(url, espansoRoot: nil, imageStore: imageStore, into: &accumulator)
        return try finish(accumulator, stageAttachments: stageAttachments)
    }

    private static func finish(
        _ accumulator: Accumulator,
        stageAttachments: Bool
    ) throws -> ImportResult {
        var result = accumulator.makeResult()
        guard !stageAttachments, !result.stagedAttachments.isEmpty else { return result }
        let promoted = try SnippetImporter.materializeAttachments(
            in: result.groups,
            attachments: result.stagedAttachments,
            imageStore: accumulator.imageStore
        )
        result.groups = promoted.groups
        result.stagedAttachments = []
        return result
    }

    // MARK: - Directory walks

    private static func importMatchDirectory(
        _ matchDir: URL,
        espansoRoot: URL?,
        imageStore: ImageAttachmentStore,
        into accumulator: inout Accumulator
    ) throws {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: matchDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw ImportError.noMatchFiles(matchDir.path)
        }

        var seedFiles: [URL] = []
        var underscoreMatchFiles: [URL] = []
        for case let fileURL as URL in enumerator {
            try accumulator.budget.registerFile(fileURL)
            guard isYAMLFile(fileURL) else { continue }
            let name = fileURL.lastPathComponent
            // package.yml / _manifest.yml are metadata, not match sets.
            if name == "package.yml" || name == "package.yaml"
                || name == "_manifest.yml" || name == "_manifest.yaml" {
                continue
            }
            // Underscore-prefixed files are not auto-loaded (reached only via imports: or config/*.yml).
            if name.hasPrefix("_") {
                underscoreMatchFiles.append(fileURL.standardizedFileURL)
                continue
            }
            seedFiles.append(fileURL.standardizedFileURL)
        }

        let configDir = espansoRoot?.appendingPathComponent("config", isDirectory: true)
        var configIsDir: ObjCBool = false
        let hasConfigDir = configDir.map { fm.fileExists(atPath: $0.path, isDirectory: &configIsDir) && configIsDir.boolValue } ?? false

        guard !seedFiles.isEmpty || hasConfigDir else {
            throw ImportError.noMatchFiles(matchDir.path)
        }

        for file in seedFiles.sorted(by: { $0.path < $1.path }) {
            let groupName = try groupNameForMatchFile(file, matchDir: matchDir, accumulator: &accumulator)
            try processFile(file, groupName: groupName, forceInclude: false, imageStore: imageStore, into: &accumulator)
        }

        let baseGroupNames = Set(accumulator.collectedFiles.map(\.groupName))

        if let espansoRoot, let configDir, hasConfigDir {
            try processConfigDirectory(
                configDir,
                espansoRoot: espansoRoot,
                matchDir: matchDir,
                baseGroupNames: baseGroupNames,
                imageStore: imageStore,
                into: &accumulator
            )
        }

        // Emit diagnostics for underscore-prefixed match files that were never referenced
        // by either `imports:` or any `config/*.yml` `extra_includes` / `includes`.
        for file in underscoreMatchFiles.sorted(by: { $0.path < $1.path }) {
            let standardized = file.standardizedFileURL
            let resolvedPath = standardized.resolvingSymlinksInPath().path
            if !accumulator.visited.contains(standardized.path) && !accumulator.visited.contains(resolvedPath) {
                let groupName = makeGroupName(for: standardized, packageRoot: nil)
                accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: "",
                    title: standardized.lastPathComponent,
                    groupName: groupName,
                    severity: .skipped,
                    reason: .unreferencedUnderscoreMatchFile
                ))
            }
        }

        try processCollectedMatches(imageStore: imageStore, into: &accumulator)

        if accumulator.groups.isEmpty
            && accumulator.snippetCount == 0
            && accumulator.totalSkipped == 0
            && accumulator.appRuleProposals.isEmpty {
            throw ImportError.noMatchFiles(matchDir.path)
        }
    }

    private static func groupNameForMatchFile(
        _ file: URL,
        matchDir: URL,
        accumulator: inout Accumulator
    ) throws -> String {
        let packageRoot = enclosingPackageRoot(of: file, under: matchDir)
        if let packageRoot {
            return try packageTitle(from: packageRoot, accumulator: &accumulator)
                ?? packageRoot.lastPathComponent
        }
        return makeGroupName(for: file, packageRoot: nil)
    }

    /// Parses Espanso `config/*.yml` app-specific rule files under the shared `ResourceBudget`
    /// and strict Espanso-root path containment, activating referenced `match/_*.yml` files and
    /// recording structured `AppRuleProposal` entries for the preview workbench.
    private static func processConfigDirectory(
        _ configDir: URL,
        espansoRoot: URL,
        matchDir: URL,
        baseGroupNames: Set<String>,
        imageStore: ImageAttachmentStore,
        into accumulator: inout Accumulator
    ) throws {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: configDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        var configFiles: [URL] = []
        for case let fileURL as URL in enumerator {
            try accumulator.budget.registerFile(fileURL)
            guard isYAMLFile(fileURL) else { continue }
            configFiles.append(fileURL.standardizedFileURL)
        }

        for configFile in configFiles.sorted(by: { $0.path < $1.path }) {
            let configName = configFile.lastPathComponent
            guard let sourceData = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: configFile) else {
                accumulator.skippedOversized += 1
                accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: "",
                    title: configName,
                    groupName: configName,
                    severity: .skipped,
                    reason: .oversizedItem
                ))
                continue
            }
            try accumulator.budget.consumeBytes(sourceData.count, from: configFile)

            let dict: [String: Any]
            do {
                dict = try loadYAMLDictionary(data: sourceData)
            } catch {
                accumulator.skippedParseFailed += 1
                accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: "",
                    title: configName,
                    groupName: configName,
                    severity: .skipped,
                    reason: .malformedImportFile
                ))
                continue
            }

            // Skip configs scoped to another OS (e.g. `filter_os: windows` or `linux`).
            if let rawOS = dict["filter_os"] as? String {
                let trimmedOS = rawOS.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !trimmedOS.isEmpty && trimmedOS != "macos" {
                    continue
                }
            }

            let filterExec = nonEmptyTrimmedString(dict["filter_exec"])
            let filterClass = nonEmptyTrimmedString(dict["filter_class"])
            let filterTitle = nonEmptyTrimmedString(dict["filter_title"])
            let disablesExpansion = (dict["enable"] != nil) && !boolValue(dict["enable"])
            let rawIncludes = stringList(dict["extra_includes"]) + stringList(dict["includes"])
            let rawExcludes = stringList(dict["extra_excludes"]) + stringList(dict["excludes"])

            let hasRuleContent = filterExec != nil
                || filterClass != nil
                || filterTitle != nil
                || disablesExpansion
                || !rawIncludes.isEmpty
                || !rawExcludes.isEmpty
            guard hasRuleContent else { continue }

            // Validate `filter_title` against the linear-time regex engine.
            if let filterTitle {
                if case .failure = LinearRegex.compile(pattern: filterTitle, caseInsensitive: true) {
                    accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: "",
                        title: configName,
                        groupName: configName,
                        severity: .skipped,
                        reason: .unsupportedScopeRegex
                    ))
                    accumulator.appRuleProposals.append(SnippetImporter.AppRuleProposal(
                        configName: configName,
                        filterExec: filterExec,
                        filterClass: filterClass,
                        filterTitleRegex: nil,
                        disablesExpansion: disablesExpansion,
                        resolvedBundleIDs: [],
                        activatedMatchFiles: [],
                        affectedGroupNames: [],
                        status: .unsupportedRegex,
                        applyGlobalMute: false
                    ))
                    continue
                }
            }

            // Resolve `filter_exec` / `filter_class` deterministically when unambiguous.
            let resolvedBundleID = EspansoAppResolver.resolveBundleID(
                filterExec: filterExec,
                filterClass: filterClass
            )
            let resolvedBundleIDs: [String] = resolvedBundleID.map { [$0] } ?? []
            var status: SnippetImporter.AppRuleProposal.ResolutionStatus = .resolved
            var execFallbackPattern: String?

            if resolvedBundleIDs.isEmpty && (filterExec != nil || filterClass != nil) {
                status = .unresolved
                if let filterExec {
                    if case .failure = LinearRegex.compile(pattern: filterExec, caseInsensitive: true) {
                        accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                            trigger: "",
                            title: configName,
                            groupName: configName,
                            severity: .skipped,
                            reason: .unsupportedScopeRegex
                        ))
                        accumulator.appRuleProposals.append(SnippetImporter.AppRuleProposal(
                            configName: configName,
                            filterExec: filterExec,
                            filterClass: filterClass,
                            filterTitleRegex: filterTitle,
                            disablesExpansion: disablesExpansion,
                            resolvedBundleIDs: [],
                            activatedMatchFiles: [],
                            affectedGroupNames: [],
                            status: .unsupportedRegex,
                            applyGlobalMute: false
                        ))
                        continue
                    }
                    execFallbackPattern = filterExec
                }
            }

            let configParentDir = configFile.deletingLastPathComponent()
            let includedURLs = try resolveConfigMatchPatterns(
                rawIncludes,
                configDir: configParentDir,
                espansoRoot: espansoRoot,
                configName: configName,
                into: &accumulator
            )
            let excludedURLs = try resolveConfigMatchPatterns(
                rawExcludes,
                configDir: configParentDir,
                espansoRoot: espansoRoot,
                configName: configName,
                into: &accumulator
            )

            var activatedFiles: [String] = []
            var includedGroupNames: Set<String> = []
            for fileURL in includedURLs {
                let groupName = try groupNameForMatchFile(fileURL, matchDir: matchDir, accumulator: &accumulator)
                do {
                    try processFile(
                        fileURL,
                        groupName: groupName,
                        forceInclude: true,
                        imageStore: imageStore,
                        into: &accumulator
                    )
                } catch let limitError as SnippetImporter.ImportError {
                    throw limitError
                } catch {
                    accumulator.skippedParseFailed += 1
                    accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: "",
                        title: fileURL.lastPathComponent,
                        groupName: groupName,
                        severity: .skipped,
                        reason: .malformedImportFile
                    ))
                    continue
                }
                let fileName = fileURL.lastPathComponent
                if !activatedFiles.contains(fileName) {
                    activatedFiles.append(fileName)
                }
                includedGroupNames.insert(groupName)
            }

            var excludedGroupNames: Set<String> = []
            for fileURL in excludedURLs {
                let groupName = try groupNameForMatchFile(fileURL, matchDir: matchDir, accumulator: &accumulator)
                excludedGroupNames.insert(groupName)
            }

            let defaultApplyGlobalMute = disablesExpansion
                && status == .resolved
                && !resolvedBundleIDs.isEmpty
                && filterTitle == nil

            var affectedGroups: Set<String> = []

            if !disablesExpansion {
                for groupName in includedGroupNames {
                    affectedGroups.insert(groupName)
                    var overlay = accumulator.groupScopes[groupName] ?? GroupScopeOverlay()
                    overlay.appendUnique(resolvedBundleIDs, to: \.includeApps)
                    if let filterTitle {
                        overlay.appendUnique([filterTitle], to: \.includeWindowTitleRegexes)
                    }
                    if let execFallbackPattern {
                        overlay.appendUnique([execFallbackPattern], to: \.includeExecPatterns)
                    }
                    accumulator.groupScopes[groupName] = overlay
                }
                for groupName in excludedGroupNames {
                    affectedGroups.insert(groupName)
                    var overlay = accumulator.groupScopes[groupName] ?? GroupScopeOverlay()
                    overlay.appendUnique(resolvedBundleIDs, to: \.excludeApps)
                    if let filterTitle {
                        overlay.appendUnique([filterTitle], to: \.excludeWindowTitleRegexes)
                    }
                    if let execFallbackPattern {
                        overlay.appendUnique([execFallbackPattern], to: \.excludeExecPatterns)
                    }
                    accumulator.groupScopes[groupName] = overlay
                }
            } else {
                let targetGroups = includedGroupNames.isEmpty ? baseGroupNames : includedGroupNames
                affectedGroups.formUnion(targetGroups)
                if !defaultApplyGlobalMute {
                    for groupName in targetGroups {
                        var overlay = accumulator.groupScopes[groupName] ?? GroupScopeOverlay()
                        overlay.appendUnique(resolvedBundleIDs, to: \.excludeApps)
                        if let filterTitle {
                            overlay.appendUnique([filterTitle], to: \.excludeWindowTitleRegexes)
                        }
                        if let execFallbackPattern {
                            overlay.appendUnique([execFallbackPattern], to: \.excludeExecPatterns)
                        }
                        accumulator.groupScopes[groupName] = overlay
                    }
                }
            }

            accumulator.appRuleProposals.append(SnippetImporter.AppRuleProposal(
                configName: configName,
                filterExec: filterExec,
                filterClass: filterClass,
                filterTitleRegex: filterTitle,
                disablesExpansion: disablesExpansion,
                resolvedBundleIDs: resolvedBundleIDs,
                activatedMatchFiles: activatedFiles,
                affectedGroupNames: affectedGroups.sorted(),
                status: status,
                applyGlobalMute: defaultApplyGlobalMute
            ))
        }
    }

    private static func resolveConfigMatchPatterns(
        _ patterns: [String],
        configDir: URL,
        espansoRoot: URL,
        configName: String,
        into accumulator: inout Accumulator
    ) throws -> [URL] {
        var resolved: [URL] = []
        var seenPaths: Set<String> = []
        let fm = FileManager.default

        for rawPattern in patterns {
            let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !pattern.isEmpty else { continue }

            // Reject absolute paths, home-relative `~` paths, and backslash paths immediately.
            if pattern.hasPrefix("/") || pattern.hasPrefix("\\") || pattern.hasPrefix("~") {
                accumulator.skippedUnsafeImports += 1
                accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: "",
                    title: configName,
                    groupName: configName,
                    severity: .skipped,
                    reason: .unsafeImportPath
                ))
                continue
            }

            if pattern.contains("*") || pattern.contains("?") {
                // Single-level filename glob inside a strictly contained directory.
                let nsPattern = pattern as NSString
                let dirPart = nsPattern.deletingLastPathComponent
                let fileGlob = nsPattern.lastPathComponent
                if dirPart.contains("*") || dirPart.contains("?") {
                    accumulator.skippedUnsafeImports += 1
                    accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: "",
                        title: configName,
                        groupName: configName,
                        severity: .skipped,
                        reason: .unsafeImportPath
                    ))
                    continue
                }
                let dirURL = resolveContainedConfigPath(
                    dirPart.isEmpty ? "." : dirPart,
                    configDir: configDir,
                    espansoRoot: espansoRoot,
                    allowBoundaryItself: true
                )
                guard let dirURL else {
                    accumulator.skippedUnsafeImports += 1
                    accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: "",
                        title: configName,
                        groupName: configName,
                        severity: .skipped,
                        reason: .unsafeImportPath
                    ))
                    continue
                }
                guard let entries = try? fm.contentsOfDirectory(
                    at: dirURL,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                ) else {
                    continue
                }
                for entry in entries.sorted(by: { $0.path < $1.path }) {
                    guard isYAMLFile(entry) else { continue }
                    let candidateName = entry.lastPathComponent
                    guard ScopePatternMatcher.matchesWindowTitle(candidateName, pattern: fileGlob) else { continue }
                    // Verify symlink target also stays strictly inside `espansoRoot`.
                    guard let safeEntry = containedURL(
                        entry.lastPathComponent,
                        within: espansoRoot,
                        relativeTo: dirURL,
                        allowBoundaryItself: false
                    ) else {
                        accumulator.skippedUnsafeImports += 1
                        accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                            trigger: "",
                            title: configName,
                            groupName: configName,
                            severity: .skipped,
                            reason: .unsafeImportPath
                        ))
                        continue
                    }
                    try accumulator.budget.registerFile(safeEntry)
                    if seenPaths.insert(safeEntry.path).inserted {
                        resolved.append(safeEntry)
                    }
                }
            } else {
                guard isImportableYAMLName(pattern),
                      let targetURL = resolveContainedConfigPath(
                          pattern,
                          configDir: configDir,
                          espansoRoot: espansoRoot,
                          allowBoundaryItself: false
                      ) else {
                    accumulator.skippedUnsafeImports += 1
                    accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: "",
                        title: configName,
                        groupName: configName,
                        severity: .skipped,
                        reason: .unsafeImportPath
                    ))
                    continue
                }
                guard fm.fileExists(atPath: targetURL.path) else { continue }
                try accumulator.budget.registerFile(targetURL)
                if seenPaths.insert(targetURL.path).inserted {
                    resolved.append(targetURL)
                }
            }
        }
        return resolved
    }

    private static func resolveContainedConfigPath(
        _ raw: String,
        configDir: URL,
        espansoRoot: URL,
        allowBoundaryItself: Bool
    ) -> URL? {
        if let fromConfig = containedURL(
            raw,
            within: espansoRoot,
            relativeTo: configDir,
            allowBoundaryItself: allowBoundaryItself
        ) {
            if FileManager.default.fileExists(atPath: fromConfig.path) || raw.hasPrefix("..") {
                return fromConfig
            }
            // Fall back to resolving relative to `espansoRoot` (e.g. `match/_vscode.yml`).
            if let fromRoot = containedURL(
                raw,
                within: espansoRoot,
                relativeTo: espansoRoot,
                allowBoundaryItself: allowBoundaryItself
            ), FileManager.default.fileExists(atPath: fromRoot.path) {
                return fromRoot
            }
            return fromConfig
        }
        return nil
    }

    private static func nonEmptyTrimmedString(_ value: Any?) -> String? {
        guard let str = value as? String else { return nil }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func importPackageDirectory(_ packageDir: URL, imageStore: ImageAttachmentStore, into accumulator: inout Accumulator) throws {
        let title = try packageTitle(from: packageDir, accumulator: &accumulator)
            ?? packageDir.lastPathComponent
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: packageDir,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw ImportError.noMatchFiles(packageDir.path)
        }

        var seedFiles: [URL] = []
        for case let fileURL as URL in enumerator {
            try accumulator.budget.registerFile(fileURL)
            guard isYAMLFile(fileURL) else { continue }
            let name = fileURL.lastPathComponent
            if name.hasPrefix("_") { continue }
            if name == "package.yml" || name == "package.yaml" { continue }
            seedFiles.append(fileURL.standardizedFileURL)
        }

        // package.yml itself may contain matches.
        for candidate in ["package.yml", "package.yaml"] {
            let pkg = packageDir.appendingPathComponent(candidate)
            if fm.fileExists(atPath: pkg.path) {
                try accumulator.budget.registerFile(pkg)
                seedFiles.append(pkg.standardizedFileURL)
            }
        }

        seedFiles = Array(Set(seedFiles.map(\.path))).map { URL(fileURLWithPath: $0) }.sorted { $0.path < $1.path }
        guard !seedFiles.isEmpty else {
            throw ImportError.noMatchFiles(packageDir.path)
        }

        for file in seedFiles {
            try processFile(file, groupName: title, forceInclude: true, imageStore: imageStore, into: &accumulator)
        }
    }

    // MARK: - File processing

    private static func processFile(
        _ fileURL: URL,
        groupName: String,
        forceInclude: Bool,
        imageStore: ImageAttachmentStore,
        into accumulator: inout Accumulator
    ) throws {
        let standardized = fileURL.standardizedFileURL
        try accumulator.budget.registerFile(standardized)
        if accumulator.visited.contains(standardized.path) { return }
        accumulator.visited.insert(standardized.path)

        let name = standardized.lastPathComponent
        if !forceInclude, name.hasPrefix("_") { return }

        // Import files are untrusted input: skip absurdly large sources instead of
        // ballooning memory in the YAML parser. Counted so the user is told.
        guard let sourceData = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: standardized) else {
            accumulator.skippedOversized += 1
            accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: "",
                title: groupName,
                groupName: groupName,
                severity: .skipped,
                reason: .oversizedItem
            ))
            return
        }
        try accumulator.budget.consumeBytes(sourceData.count, from: standardized)

        let root: [String: Any]
        do {
            root = try loadYAMLDictionary(data: sourceData)
        } catch {
            throw ImportError.parseFailed(standardized.path, error.localizedDescription)
        }

        // Collect top-level global_vars from every parsed YAML file in the tree.
        if let rawGlobalVars = root["global_vars"] as? [Any] {
            for entry in rawGlobalVars {
                if let dict = entry as? [String: Any], let parsed = parseVar(dict) {
                    accumulator.globalVars[parsed.name] = parsed
                }
            }
        }

        // Resolve imports first (relative to this file's directory).
        if let imports = root["imports"] as? [Any] {
            let baseDir = standardized.deletingLastPathComponent()
            for entry in imports {
                guard let raw = entry as? String, !raw.isEmpty else { continue }
                // §hardening: import files are untrusted input. An `imports:` entry may
                // only name a YAML file inside this file's directory — absolute targets
                // and `..` escapes would let an untrusted package read any user-readable
                // file, so they are refused and counted instead of followed.
                guard isImportableYAMLName(raw),
                      let importedURL = containedURL(raw, relativeTo: baseDir) else {
                    accumulator.skippedUnsafeImports += 1
                    accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: "",
                        title: "",
                        groupName: groupName,
                        severity: .skipped,
                        reason: .unsafeImportPath
                    ))
                    continue
                }
                // Imports may target underscore-prefixed private match sets.
                guard FileManager.default.fileExists(atPath: importedURL.path) else { continue }
                let importedGroup = makeGroupName(for: importedURL, packageRoot: nil)
                do {
                    try processFile(importedURL, groupName: importedGroup, forceInclude: true, imageStore: imageStore, into: &accumulator)
                } catch let limitError as SnippetImporter.ImportError {
                    throw limitError
                } catch {
                    // §robustness: one malformed imported file must not abort the whole
                    // batch — skip it, count it, keep processing siblings. The top-level
                    // entry file keeps its throwing contract (see `importFrom`).
                    accumulator.skippedParseFailed += 1
                    accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: "",
                        title: importedGroup,
                        groupName: importedGroup,
                        severity: .skipped,
                        reason: .malformedImportFile
                    ))
                }
            }
        }

        let matches = root["matches"] as? [Any] ?? []
        guard !matches.isEmpty else { return }

        let baseDir = standardized.deletingLastPathComponent()
        accumulator.collectedFiles.append(CollectedFile(
            groupName: groupName,
            baseDir: baseDir,
            matches: matches
        ))
    }

    /// Pass 2: once all files and `global_vars:` in the imported tree have been collected,
    /// build the cross-file `type: match` dependency graph for cycle detection and emit snippets.
    private static func processCollectedMatches(
        imageStore: ImageAttachmentStore,
        into accumulator: inout Accumulator
    ) throws {
        // Build trigger -> referenced match-triggers map for cross-file cycle detection.
        var matchDeps: [String: Set<String>] = [:]
        for file in accumulator.collectedFiles {
            for entry in file.matches {
                guard let match = entry as? [String: Any] else { continue }
                let triggers = collectTriggers(from: match)
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                guard !triggers.isEmpty else { continue }

                var localVars: [String: EspansoVar] = [:]
                if let rawVars = match["vars"] as? [Any] {
                    for v in rawVars {
                        if let dict = v as? [String: Any], let parsed = parseVar(dict) {
                            localVars[parsed.name] = parsed
                        }
                    }
                }
                var targets: Set<String> = []
                for v in localVars.values {
                    if case .match(let target) = v.kind, !target.isEmpty {
                        targets.insert(target)
                    }
                }
                // Also inspect payload references to global_vars of type: match.
                let rawPayload = (match["form"] as? String)
                    ?? (match["replace"] as? String)
                    ?? (match["markdown"] as? String)
                    ?? ""
                for ref in referencedVariableRoots(in: rawPayload) {
                    if localVars[ref] == nil,
                       let globalVar = accumulator.globalVars[ref],
                       case .match(let target) = globalVar.kind,
                       !target.isEmpty {
                        targets.insert(target)
                    }
                }
                if !targets.isEmpty {
                    for trigger in triggers {
                        matchDeps[trigger, default: []].formUnion(targets)
                    }
                }
            }
        }
        accumulator.triggerMatchDependencies = matchDeps

        for file in accumulator.collectedFiles {
            var snippets: [SnippetModel] = accumulator.pendingSnippets[file.groupName] ?? []
            for entry in file.matches {
                guard let match = entry as? [String: Any] else {
                    try accumulator.budget.consumeSnippets()
                    accumulator.skippedVars += 1
                    accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: "",
                        title: "",
                        groupName: file.groupName,
                        severity: .skipped,
                        reason: .unsupportedMatch
                    ))
                    continue
                }
                try appendSnippets(
                    from: match,
                    groupName: file.groupName,
                    baseDir: file.baseDir,
                    imageStore: imageStore,
                    into: &snippets,
                    counters: &accumulator
                )
            }
            accumulator.pendingSnippets[file.groupName] = snippets
        }
    }

    private static func appendSnippets(
        from match: [String: Any],
        groupName: String,
        baseDir: URL,
        imageStore: ImageAttachmentStore,
        into snippets: inout [SnippetModel],
        counters: inout Accumulator
    ) throws {
        try counters.budget.consumeSnippets()

        var rawTriggers = collectTriggers(from: match)
        var primaryTrigger = rawTriggers.first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let label = (match["label"] as? String) ?? ""
        var diagnosticTitle = label.isEmpty ? primaryTrigger : label
        var isRegexTrigger = false
        var isParameterizedTrigger = false
        var translatedRegex = false
        // Capture names a regex or parameterized trigger hands the replacement as `{{name}}`.
        var regexCaptureNames: Set<String> = []

        if let rawRegex = match["regex"] {
            guard let regexString = rawRegex as? String else {
                counters.skippedRegex += 1
                counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: primaryTrigger,
                    title: diagnosticTitle,
                    groupName: groupName,
                    severity: .skipped,
                    reason: .regexTrigger
                ))
                return
            }
            let regexTrigger = regexString.trimmingCharacters(in: .whitespacesAndNewlines)
            if regexTrigger.isEmpty {
                // Empty regex falls through as a triggerless search-only candidate (never saved as regex).
                rawTriggers = []
                primaryTrigger = ""
            } else if let translated = translateSimpleRegex(regexTrigger) {
                // Simple patterns become structured parameterized triggers (prefix-indexed, no regex
                // engine); anything else must compile on the linear-time engine, or it is skipped.
                isParameterizedTrigger = true
                translatedRegex = true
                regexCaptureNames = translated.slotNames
                rawTriggers = [translated.trigger]
                primaryTrigger = translated.trigger
                diagnosticTitle = label.isEmpty ? translated.trigger : label
            } else {
                switch LinearRegex.compile(pattern: regexTrigger) {
                case .success(let compiled):
                    isRegexTrigger = true
                    regexCaptureNames = Set(compiled.captureGroupNames)
                    rawTriggers = [regexTrigger]
                    primaryTrigger = regexTrigger
                    diagnosticTitle = label.isEmpty ? regexTrigger : label
                case .failure:
                    counters.skippedRegex += 1
                    counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: regexTrigger,
                        title: label.isEmpty ? regexTrigger : label,
                        groupName: groupName,
                        severity: .skipped,
                        reason: .regexTrigger
                    ))
                    return
                }
            }
        }
        if let rawImagePath = match["image_path"] as? String, !rawImagePath.isEmpty {
            try appendImageSnippets(
                from: match,
                groupName: groupName,
                rawImagePath: rawImagePath,
                baseDir: baseDir,
                imageStore: imageStore,
                into: &snippets,
                counters: &counters
            )
            return
        }

        // Parse local vars (if any).
        var localVars: [String: EspansoVar] = [:]
        if let rawVars = match["vars"] as? [Any], !rawVars.isEmpty {
            for entry in rawVars {
                guard let dict = entry as? [String: Any], let parsed = parseVar(dict) else {
                    counters.skippedVars += 1
                    counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: primaryTrigger,
                        title: diagnosticTitle,
                        groupName: groupName,
                        severity: .skipped,
                        reason: .unsupportedVariable
                    ))
                    return
                }
                // Shell and script variables are imported as unapproved executable macros
                // (never executed during import) and surfaced under Needs Review.
                switch parsed.kind {
                case .unsupported:
                    counters.skippedVars += 1
                    counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                        trigger: primaryTrigger,
                        title: diagnosticTitle,
                        groupName: groupName,
                        severity: .skipped,
                        reason: .unsupportedVariable
                    ))
                    return
                default:
                    localVars[parsed.name] = parsed
                }
            }
        }

        // Determine raw payload: form:, replace:, markdown:, or html:.
        // `markdown:` imports losslessly as formatted Markdown (`isPlainText: false`).
        // Simple `html:` matches are converted to Markdown best-effort; complex HTML stays skipped.
        var isMarkdownFormatted = false
        var translatedForm = false
        var payload: String
        if let formLayout = match["form"] as? String {
            let fields = extractFormFields(match["form_fields"])
            payload = translateForm(layout: formLayout, fields: fields)
            translatedForm = true
        } else if let replace = match["replace"] as? String {
            payload = replace
        } else if let markdown = match["markdown"] as? String {
            payload = markdown
            isMarkdownFormatted = true
        } else if let html = match["html"] as? String {
            guard let converted = MarkdownImportConverter.htmlToMarkdown(html) else {
                counters.skippedHtml += 1
                counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: primaryTrigger,
                    title: diagnosticTitle,
                    groupName: groupName,
                    severity: .skipped,
                    reason: .htmlMatch
                ))
                return
            }
            payload = converted
            isMarkdownFormatted = true
        } else if match["html"] != nil {
            counters.skippedHtml += 1
            counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: primaryTrigger,
                title: diagnosticTitle,
                groupName: groupName,
                severity: .skipped,
                reason: .htmlMatch
            ))
            return
        } else {
            counters.skippedVars += 1
            counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: primaryTrigger,
                title: diagnosticTitle,
                groupName: groupName,
                severity: .skipped,
                reason: .unsupportedMatch
            ))
            return
        }

        let trimmedTriggers = rawTriggers
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let ownTriggerSet = Set(trimmedTriggers)

        // Resolve local vars and cross-file global_vars into native DevType macros.
        var translatedVar = false
        var translatedMatchRef = false
        var hasExecutableMacro = false
        if !localVars.isEmpty || !counters.globalVars.isEmpty || payload.contains("{{") {
            let resolved = resolveEspansoVariables(
                in: payload,
                localVars: localVars,
                globalVars: counters.globalVars,
                ownTriggers: ownTriggerSet,
                triggerMatchDependencies: counters.triggerMatchDependencies,
                resolvingStack: [],
                depth: 0,
                allowedCaptureNames: regexCaptureNames
            )
            switch resolved {
            case .success(let output, let didTranslateVar, let didTranslateForm, let didTranslateMatch, let didTranslateExecutable):
                payload = output
                translatedVar = translatedVar || didTranslateVar
                translatedForm = translatedForm || didTranslateForm
                translatedMatchRef = translatedMatchRef || didTranslateMatch
                hasExecutableMacro = hasExecutableMacro || didTranslateExecutable
            case .skip(let reason):
                counters.skippedVars += 1
                counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: primaryTrigger,
                    title: diagnosticTitle,
                    groupName: groupName,
                    severity: .skipped,
                    reason: reason
                ))
                return
            }
        }

        // §3.8: Only an actual Espanso variable reference — `{{identifier}}` naming
        // something DevType cannot resolve — is a reason to skip.
        if containsUnresolvableEspansoVariable(payload, allowedCaptureNames: regexCaptureNames) {
            counters.skippedVars += 1
            counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: primaryTrigger,
                title: diagnosticTitle,
                groupName: groupName,
                severity: .skipped,
                reason: .unsupportedVariable
            ))
            return
        }

        // §3.8: `word` / `left_word` / `right_word` → requireWordBoundary.
        // Parameterized triggers always require a trailing delimiter.
        let word = boolValue(match["word"])
        let leftWord = boolValue(match["left_word"])
        let rightWord = boolValue(match["right_word"])
        let requireWordBoundary = isParameterizedTrigger || word || leftWord || rightWord
        // §3.8 / enhancement plan 1.4: `propagate_case` implies case-insensitive matching and maps
        // onto `SnippetModel.propagateCase`, whose shapes are Espanso's under its default
        // `uppercase_style: uppercase`. The two other styles change how a one-letter or Capitalized
        // trigger shapes the output (`capitalize`, `capitalize_words`); DevType has no equivalent,
        // so those are counted and reported rather than adapted silently.
        let propagateCase = boolValue(match["propagate_case"])
        let hasUnadaptedUppercaseStyle: Bool
        if propagateCase, let style = match["uppercase_style"] as? String,
           Self.unadaptedUppercaseStyles.contains(style) {
            counters.uppercaseStyleNotAdaptedCount += 1
            hasUnadaptedUppercaseStyle = true
        } else {
            hasUnadaptedUppercaseStyle = false
        }
        // §3.8: `apps:` / `exclude_apps:` → SnippetModel.includeApps / excludeApps (§4.4).
        let includeApps = stringList(match["apps"])
        let excludeApps = stringList(match["exclude_apps"])
        if !includeApps.isEmpty || !excludeApps.isEmpty { counters.appScopedCount += 1 }
        // §3.8: `search_terms:` are exactly DevType tags.
        let tags = stringList(match["search_terms"])
        let replacement = payload.replacingOccurrences(of: "$|$", with: "{{cursor}}")

        var validTriggers: [String] = []
        var seenTriggers: Set<String> = []
        var sawOversized = false
        for trigger in rawTriggers {
            let trimmed = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if SnippetImporter.SnippetImportLimits.isOversized(
                trigger: trimmed, replacement: replacement
            ) {
                sawOversized = true
                counters.skippedOversized += 1
                counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: trimmed,
                    title: label.isEmpty ? trimmed : label,
                    groupName: groupName,
                    severity: .skipped,
                    reason: .oversizedItem
                ))
                continue
            }
            if seenTriggers.insert(trimmed).inserted {
                validTriggers.append(trimmed)
            }
        }
        let primary: String
        let aliases: [String]
        let title: String
        if let firstTrigger = validTriggers.first {
            primary = firstTrigger
            aliases = (isRegexTrigger || isParameterizedTrigger)
                ? []
                : Array(validTriggers.dropFirst().prefix(SnippetModel.maxTriggerAliases))
            title = label.isEmpty ? primary : label
            if validTriggers.count - 1 > aliases.count {
                counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: primary,
                    title: title,
                    groupName: groupName,
                    severity: .downgraded,
                    reason: .triggerAliasesDropped
                ))
            }
        } else {
            if sawOversized { return }
            let hasBody = !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            guard hasBody else {
                counters.skippedEmptyTrigger += 1
                counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: "",
                    title: label,
                    groupName: groupName,
                    severity: .skipped,
                    reason: .missingTrigger
                ))
                return
            }
            let derivedTitle = label.isEmpty
                ? SnippetImporter.fallbackTitle(from: replacement)
                : label
            if SnippetImporter.SnippetImportLimits.isOversized(
                trigger: "", replacement: replacement
            ) {
                counters.skippedOversized += 1
                counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: "",
                    title: derivedTitle,
                    groupName: groupName,
                    severity: .skipped,
                    reason: .oversizedItem
                ))
                return
            }
            primary = ""
            aliases = []
            title = derivedTitle
        }
        snippets.append(SnippetModel(
            title: title,
            label: label,
            triggerKeyword: primary,
            triggerAliases: aliases,
            replacementText: replacement,
            isCaseSensitive: isRegexTrigger ? !propagateCase : false,
            propagateCase: propagateCase,
            requireWordBoundary: requireWordBoundary,
            delimiterModeOverride: (isParameterizedTrigger || requireWordBoundary) ? .keepDelimiter : nil,
            isPlainText: !isMarkdownFormatted,
            contentFormat: isMarkdownFormatted ? .markdown : nil,
            enabled: true,
            tags: tags,
            includeApps: includeApps,
            excludeApps: excludeApps,
            isRegexTrigger: isRegexTrigger,
            isParameterizedTrigger: isParameterizedTrigger
        ))
        counters.snippetCount += 1

        if hasUnadaptedUppercaseStyle {
            counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: primary,
                title: title,
                groupName: groupName,
                severity: .downgraded,
                reason: .uppercaseStyleNotAdapted
            ))
        }
        if hasExecutableMacro || ScriptMacroExtractor.containsExecutableMacros(replacement) {
            counters.executableCount += 1
            counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: primary,
                title: title,
                groupName: groupName,
                severity: .needsReview,
                reason: .executableRequiresApproval
            ))
        }
        if translatedRegex {
            counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: primary,
                title: title,
                groupName: groupName,
                severity: .translated,
                reason: .regexTriggerTranslated
            ))
        } else if translatedForm {
            counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: primary,
                title: title,
                groupName: groupName,
                severity: .translated,
                reason: .formTranslated
            ))
        } else if translatedMatchRef {
            counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: primary,
                title: title,
                groupName: groupName,
                severity: .translated,
                reason: .matchReferenceTranslated
            ))
        } else if translatedVar {
            counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: primary,
                title: title,
                groupName: groupName,
                severity: .translated,
                reason: .variableTranslated
            ))
        }
    }

    // MARK: - Form & Variable Translation

    private static let maxVariableResolutionDepth = 16

    private enum EspansoVarKind {
        case date(format: String?, offsetSeconds: Int?, locale: String?)
        case clipboard
        case random(choices: [String])
        case choice(values: [String])
        case echo(text: String)
        case form(layout: String, fields: [String: [String: Any]])
        case match(trigger: String)
        case shell(cmd: String)
        case script(args: [String])
        case unsupported(String)
    }

    private struct EspansoVar {
        let name: String
        let kind: EspansoVarKind
    }

    private struct CollectedFile {
        let groupName: String
        let baseDir: URL
        let matches: [Any]
    }

    private enum VariableResolutionOutcome {
        case success(String, translatedVar: Bool, translatedForm: Bool, translatedMatch: Bool, hasExecutable: Bool)
        case skip(SnippetImporter.ImportDiagnosticReason)
    }

    private static let formFieldPlaceholderRegex = try? NSRegularExpression(
        pattern: "\\[\\[([^\\[\\]\\n]+)\\]\\]",
        options: []
    )

    private static func parseVar(_ dict: [String: Any]) -> EspansoVar? {
        guard let rawName = dict["name"] as? String else { return nil }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let type = (dict["type"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let params = dict["params"] as? [String: Any] ?? [:]

        switch type {
        case "date":
            let format = params["format"] as? String
            let offsetSeconds = intValue(params["offset"])
            let rawLocale = (params["locale"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let locale = (rawLocale?.isEmpty == false) ? rawLocale : nil
            return EspansoVar(name: name, kind: .date(format: format, offsetSeconds: offsetSeconds, locale: locale))
        case "clipboard":
            return EspansoVar(name: name, kind: .clipboard)
        case "random":
            let choices = stringList(params["choices"])
            return EspansoVar(name: name, kind: .random(choices: choices))
        case "choice":
            let values = extractChoiceValues(params["values"])
            return EspansoVar(name: name, kind: .choice(values: values))
        case "echo":
            let text = (params["echo"] as? String) ?? ""
            return EspansoVar(name: name, kind: .echo(text: text))
        case "form":
            let layout = (params["layout"] as? String) ?? ""
            let fields = extractFormFields(params["fields"])
            return EspansoVar(name: name, kind: .form(layout: layout, fields: fields))
        case "match":
            let trigger = (params["trigger"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return EspansoVar(name: name, kind: .match(trigger: trigger))
        case "shell":
            let cmd = (params["cmd"] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return EspansoVar(name: name, kind: .shell(cmd: cmd))
        case "script":
            let args = stringList(params["args"])
            return EspansoVar(name: name, kind: .script(args: args))
        default:
            return EspansoVar(name: name, kind: .unsupported(type))
        }
    }

    private static func extractFormFields(_ raw: Any?) -> [String: [String: Any]] {
        guard let dict = raw as? [String: Any] else { return [:] }
        var result: [String: [String: Any]] = [:]
        for (key, value) in dict {
            if let fieldDict = value as? [String: Any] {
                result[key.trimmingCharacters(in: .whitespacesAndNewlines)] = fieldDict
            }
        }
        return result
    }

    private static func extractChoiceValues(_ raw: Any?) -> [String] {
        if let single = raw as? String {
            return single.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        guard let list = raw as? [Any] else { return [] }
        var values: [String] = []
        for item in list {
            if let str = item as? String {
                let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { values.append(trimmed) }
            } else if let obj = item as? [String: Any] {
                let candidate = (obj["id"] as? String) ?? (obj["label"] as? String) ?? ""
                let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { values.append(trimmed) }
            }
        }
        return values
    }

    private static func escapeMacroBodyComponent(_ text: String, stripColons: Bool) -> String {
        var escaped = text.replacingOccurrences(of: "%", with: "%%")
        if stripColons {
            escaped = escaped.replacingOccurrences(of: ":", with: " ")
        }
        return escaped
    }

    private static func makeFillToken(name: String, field: [String: Any]?) -> String {
        let safeName = escapeMacroBodyComponent(name, stripColons: true)
        let fieldType = (field?["type"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let multiline = boolValue(field?["multiline"])
        let defaultVal = (field?["default"] as? String) ?? ""
        let escapedDefault = escapeMacroBodyComponent(defaultVal, stripColons: false)

        if fieldType == "choice" || fieldType == "list" {
            let options = extractChoiceValues(field?["values"])
                .map { escapeMacroBodyComponent($0, stripColons: true) }
                .filter { !$0.isEmpty }
            if !options.isEmpty {
                var body = "name=\(safeName):" + options.joined(separator: ":")
                if !escapedDefault.isEmpty {
                    body += ":default=\(escapedDefault)"
                }
                return "%fillpopup:\(body)%"
            }
        }

        let keyword = multiline ? "fillarea" : "filltext"
        if !escapedDefault.isEmpty {
            return "%\(keyword):name=\(safeName):default=\(escapedDefault)%"
        }
        return "%\(keyword):name=\(safeName)%"
    }

    private static func translateForm(layout: String, fields: [String: [String: Any]]) -> String {
        guard let regex = formFieldPlaceholderRegex else { return layout }
        let ns = layout as NSString
        let matches = regex.matches(in: layout, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return layout }

        var output = ""
        var cursor = 0
        for match in matches where match.numberOfRanges >= 2 {
            let fullRange = match.range(at: 0)
            if fullRange.location > cursor {
                output += ns.substring(with: NSRange(location: cursor, length: fullRange.location - cursor))
            }
            let fieldName = ns.substring(with: match.range(at: 1))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            output += makeFillToken(name: fieldName, field: fields[fieldName])
            cursor = fullRange.location + fullRange.length
        }
        if cursor < ns.length {
            output += ns.substring(from: cursor)
        }
        return output
    }

    private static func referencedVariableRoots(in text: String) -> [String] {
        guard text.contains("{{"), let regex = espansoVariableRegex else { return [] }
        let ns = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        return matches.compactMap { match -> String? in
            guard match.numberOfRanges >= 2 else { return nil }
            let identifier = ns.substring(with: match.range(at: 1))
            return identifier.components(separatedBy: ".").first
        }
    }

    private static func resolveEspansoVariables(
        in text: String,
        localVars: [String: EspansoVar],
        globalVars: [String: EspansoVar],
        ownTriggers: Set<String>,
        triggerMatchDependencies: [String: Set<String>],
        resolvingStack: Set<String>,
        depth: Int,
        allowedCaptureNames: Set<String> = []
    ) -> VariableResolutionOutcome {
        guard depth <= maxVariableResolutionDepth else {
            return .skip(.circularVariableReference)
        }
        guard text.contains("{{"), let regex = espansoVariableRegex else {
            return .success(text, translatedVar: false, translatedForm: false, translatedMatch: false, hasExecutable: false)
        }

        let ns = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else {
            return .success(text, translatedVar: false, translatedForm: false, translatedMatch: false, hasExecutable: false)
        }

        var output = ""
        var cursor = 0
        var didTranslateVar = false
        var didTranslateForm = false
        var didTranslateMatch = false
        var didTranslateExecutable = false

        for match in matches where match.numberOfRanges >= 2 {
            let fullRange = match.range(at: 0)
            if fullRange.location > cursor {
                output += ns.substring(with: NSRange(location: cursor, length: fullRange.location - cursor))
            }
            let fullTag = ns.substring(with: fullRange)
            let identifier = ns.substring(with: match.range(at: 1))
            let parts = identifier.components(separatedBy: ".")
            let root = parts.first ?? identifier
            let subField = parts.count > 1 ? parts.dropFirst().joined(separator: ".") : nil

            let varDef = localVars[root] ?? globalVars[root]
            guard let resolvedVar = varDef else {
                if devTypeResolvableTags.contains(root.lowercased())
                    || (subField == nil && allowedCaptureNames.contains(root)) {
                    output += fullTag
                    cursor = fullRange.location + fullRange.length
                    continue
                }
                return .skip(.unsupportedVariable)
            }

            if resolvingStack.contains(root) {
                return .skip(.circularVariableReference)
            }

            let nextStack = resolvingStack.union([root])
            let replacementPiece: String

            switch resolvedVar.kind {
            case .shell(let cmd):
                guard !cmd.isEmpty else { return .skip(.shellVariable) }
                replacementPiece = makeExecutableMacroToken(kind: .shell, command: cmd)
                didTranslateVar = true
                didTranslateExecutable = true
            case .script(let args):
                guard !args.isEmpty else { return .skip(.scriptVariable) }
                let command = shellQuotedCommand(from: args)
                replacementPiece = makeExecutableMacroToken(kind: .script, command: command)
                didTranslateVar = true
                didTranslateExecutable = true
            case .unsupported:
                return .skip(.unsupportedVariable)
            case .clipboard:
                replacementPiece = "{{clipboard}}"
                didTranslateVar = true
            case .date(let format, let offsetSeconds, let locale):
                replacementPiece = translateDateMacro(format: format, offsetSeconds: offsetSeconds, locale: locale)
                didTranslateVar = true
            case .random(let choices):
                guard !choices.isEmpty else { return .skip(.unsupportedVariable) }
                replacementPiece = translateRandomMacro(choices: choices)
                didTranslateVar = true
            case .choice(let values):
                guard !values.isEmpty else { return .skip(.unsupportedVariable) }
                let safeName = escapeMacroBodyComponent(resolvedVar.name, stripColons: true)
                let options = values
                    .map { escapeMacroBodyComponent($0, stripColons: true) }
                    .filter { !$0.isEmpty }
                guard !options.isEmpty else { return .skip(.unsupportedVariable) }
                replacementPiece = "%fillpopup:name=\(safeName):\(options.joined(separator: ":"))%"
                didTranslateVar = true
            case .echo(let echoText):
                let nested = resolveEspansoVariables(
                    in: echoText,
                    localVars: localVars,
                    globalVars: globalVars,
                    ownTriggers: ownTriggers,
                    triggerMatchDependencies: triggerMatchDependencies,
                    resolvingStack: nextStack,
                    depth: depth + 1,
                    allowedCaptureNames: allowedCaptureNames
                )
                switch nested {
                case .success(let resolvedText, let subVar, let subForm, let subMatch, let subExec):
                    replacementPiece = resolvedText
                    didTranslateVar = true || subVar
                    didTranslateForm = didTranslateForm || subForm
                    didTranslateMatch = didTranslateMatch || subMatch
                    didTranslateExecutable = didTranslateExecutable || subExec
                case .skip(let reason):
                    return .skip(reason)
                }
            case .form(let layout, let fields):
                if let subField, !subField.isEmpty {
                    replacementPiece = makeFillToken(name: subField, field: fields[subField])
                    didTranslateForm = true
                } else {
                    let formTranslated = translateForm(layout: layout, fields: fields)
                    let nested = resolveEspansoVariables(
                        in: formTranslated,
                        localVars: localVars,
                        globalVars: globalVars,
                        ownTriggers: ownTriggers,
                        triggerMatchDependencies: triggerMatchDependencies,
                        resolvingStack: nextStack,
                        depth: depth + 1,
                        allowedCaptureNames: allowedCaptureNames
                    )
                    switch nested {
                    case .success(let resolvedText, let subVar, _, let subMatch, let subExec):
                        replacementPiece = resolvedText
                        didTranslateForm = true
                        didTranslateVar = didTranslateVar || subVar
                        didTranslateMatch = didTranslateMatch || subMatch
                        didTranslateExecutable = didTranslateExecutable || subExec
                    case .skip(let reason):
                        return .skip(reason)
                    }
                }
            case .match(let targetTrigger):
                guard !targetTrigger.isEmpty else { return .skip(.unsupportedVariable) }
                if hasMatchCycle(
                    startingAt: targetTrigger,
                    forbiddenTriggers: ownTriggers,
                    dependencies: triggerMatchDependencies
                ) {
                    return .skip(.circularVariableReference)
                }
                let escapedTrigger = escapeMacroBodyComponent(targetTrigger, stripColons: false)
                replacementPiece = "%snippet:\(escapedTrigger)%"
                didTranslateMatch = true
            }

            output += replacementPiece
            if output.count > SnippetImporter.SnippetImportLimits.maxReplacementCharacters {
                return .skip(.oversizedItem)
            }
            cursor = fullRange.location + fullRange.length
        }

        if cursor < ns.length {
            output += ns.substring(from: cursor)
        }
        return .success(
            output,
            translatedVar: didTranslateVar,
            translatedForm: didTranslateForm,
            translatedMatch: didTranslateMatch,
            hasExecutable: didTranslateExecutable
        )
    }

    private static func makeExecutableMacroToken(kind: ScriptMacroKind, command: String) -> String {
        if !command.contains("}}"), !command.contains("{{") {
            return "{{\(kind.rawValue):\(command)}}"
        }
        let escaped = escapeMacroBodyComponent(command, stripColons: false)
        return "%\(kind.rawValue):\(escaped)%"
    }

    private static func shellQuotedCommand(from args: [String]) -> String {
        let safeCharset = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-./:@+="))
        return args.map { arg in
            if !arg.isEmpty, arg.unicodeScalars.allSatisfy({ safeCharset.contains($0) }) {
                return arg
            }
            let escaped = arg.replacingOccurrences(of: "'", with: "'\\''")
            return "'\(escaped)'"
        }.joined(separator: " ")
    }

    /// Detects direct or transitive cycles in `type: match` trigger references within a bounded depth.
    private static func hasMatchCycle(
        startingAt target: String,
        forbiddenTriggers: Set<String>,
        dependencies: [String: Set<String>]
    ) -> Bool {
        if forbiddenTriggers.contains(target) { return true }
        var stack: [(trigger: String, path: Set<String>, depth: Int)] = [
            (target, forbiddenTriggers.union([target]), 0)
        ]
        while let current = stack.popLast() {
            if current.depth >= maxVariableResolutionDepth {
                return true
            }
            guard let nextTargets = dependencies[current.trigger] else { continue }
            for next in nextTargets {
                if current.path.contains(next) {
                    return true
                }
                stack.append((next, current.path.union([next]), current.depth + 1))
            }
        }
        return false
    }

    private static func translateDateMacro(format: String?, offsetSeconds: Int?, locale: String?) -> String {
        let pattern = format.map(convertStrftimeToDateFormat) ?? ""
        let offsetSpec = offsetSeconds.flatMap(formatDateOffsetSpec)
        // An unresolvable or unsafe locale is dropped rather than written verbatim into the
        // macro, where `}}` or `:` from the imported file would rewrite the expansion.
        let localeSpec = locale.flatMap(DateFormatLibrary.importableLocaleModifier).map { "locale=\($0)" }

        var specParts: [String] = []
        if !pattern.isEmpty {
            specParts.append(pattern)
        }
        if let offsetSpec {
            specParts.append(offsetSpec)
        }
        if let localeSpec {
            specParts.append(localeSpec)
        }
        if specParts.isEmpty {
            return "{{date}}"
        }
        return "{{date:\(specParts.joined(separator: ":"))}}"
    }

    private static func formatDateOffsetSpec(_ seconds: Int) -> String? {
        guard seconds != 0 else { return nil }
        let sign = seconds >= 0 ? "+" : "-"
        let magnitude = abs(seconds)
        if magnitude % 86_400 == 0 {
            let days = magnitude / 86_400
            guard days <= 999_999 else { return nil }
            return "\(sign)\(days)d"
        }
        if magnitude % 3_600 == 0 {
            let hours = magnitude / 3_600
            guard hours <= 999_999 else { return nil }
            return "\(sign)\(hours)h"
        }
        if magnitude % 60 == 0 {
            let minutes = magnitude / 60
            guard minutes <= 999_999 else { return nil }
            return "\(sign)\(minutes)m"
        }
        if magnitude <= 999_999 {
            return "\(sign)\(magnitude)s"
        }
        let days = magnitude / 86_400
        let rem = magnitude % 86_400
        guard days <= 999_999 else { return nil }
        return "\(sign)\(days)d\(sign)\(rem)s"
    }

    /// Converts common Espanso/chrono `strftime` format strings into UTS #35 `DateFormatter` patterns.
    static func convertStrftimeToDateFormat(_ strftime: String) -> String {
        var result = ""
        var literalBuffer = ""

        func flushLiteral() {
            guard !literalBuffer.isEmpty else { return }
            let needsQuoting = literalBuffer.contains { ($0 >= "A" && $0 <= "Z") || ($0 >= "a" && $0 <= "z") }
            if needsQuoting {
                let escaped = literalBuffer.replacingOccurrences(of: "'", with: "''")
                result += "'\(escaped)'"
            } else {
                result += literalBuffer
            }
            literalBuffer = ""
        }

        var index = strftime.startIndex
        while index < strftime.endIndex {
            let ch = strftime[index]
            if ch == "%" {
                let next = strftime.index(after: index)
                guard next < strftime.endIndex else {
                    literalBuffer.append(ch)
                    break
                }
                let code = strftime[next]
                let mapped: String?
                switch code {
                case "Y": mapped = "yyyy"
                case "y": mapped = "yy"
                case "m": mapped = "MM"
                case "d": mapped = "dd"
                case "e": mapped = "d"
                case "B": mapped = "MMMM"
                case "b", "h": mapped = "MMM"
                case "A": mapped = "EEEE"
                case "a": mapped = "EEE"
                case "H": mapped = "HH"
                case "k": mapped = "H"
                case "I": mapped = "hh"
                case "l": mapped = "h"
                case "M": mapped = "mm"
                case "S": mapped = "ss"
                case "p", "P": mapped = "a"
                case "Z": mapped = "zzz"
                case "z": mapped = "Z"
                case "j": mapped = "DDD"
                case "F": mapped = "yyyy-MM-dd"
                case "T": mapped = "HH:mm:ss"
                case "R": mapped = "HH:mm"
                case "D": mapped = "MM/dd/yy"
                case "%":
                    literalBuffer.append("%")
                    index = strftime.index(after: next)
                    continue
                default:
                    mapped = nil
                }
                if let mapped {
                    flushLiteral()
                    result += mapped
                } else {
                    literalBuffer.append("%")
                    literalBuffer.append(code)
                }
                index = strftime.index(after: next)
                continue
            }
            literalBuffer.append(ch)
            index = strftime.index(after: index)
        }
        flushLiteral()
        return result
    }

    private static func translateRandomMacro(choices: [String]) -> String {
        let sanitized = choices.map { $0.replacingOccurrences(of: "|", with: " ") }
        let spec = sanitized.joined(separator: "|")
        if spec.contains("}") {
            let escaped = escapeMacroBodyComponent(spec, stripColons: false)
            return "%random:\(escaped)%"
        }
        return "{{random:\(spec)}}"
    }

    private static func intValue(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let n = value as? NSNumber { return n.intValue }
        if let s = value as? String { return Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return nil
    }

    /// §3.8: Espanso variable syntax is `{{name}}` / `{{name.field}}` / `{{form.field}}`.
    ///
    /// Literal text such as `{{ hello }}`, `{{1}}`, or a Handlebars snippet the user is
    /// deliberately expanding is **not** variable syntax and must survive the import. DevType's
    /// own mustache tags are also fine — they resolve at expansion time.
    static func containsUnresolvableEspansoVariable(
        _ text: String,
        allowedCaptureNames: Set<String> = []
    ) -> Bool {
        guard text.contains("{{"), let regex = espansoVariableRegex else { return false }
        let ns = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: ns.length))
        for match in matches where match.numberOfRanges >= 2 {
            let rawIdentifier = ns.substring(with: match.range(at: 1))
            if !rawIdentifier.contains("."), allowedCaptureNames.contains(rawIdentifier) {
                continue
            }
            let identifier = rawIdentifier.lowercased()
            let root = identifier.components(separatedBy: ".").first ?? identifier
            if !devTypeResolvableTags.contains(root) { return true }
        }
        return false
    }

    // MARK: - Conservative Regex-to-Parameterized Trigger Translation

    private static let regexMetaCharacters: Set<Character> = [
        "^", "$", "(", ")", "[", "]", "|", "*", "+", "?", ".", "{", "}", "\\"
    ]

    private static let escapableLiteralPunctuation: Set<Character> = [
        ".", "/", "-", ":", "_", "#", "@"
    ]

    /// Conservatively translates simple Espanso `regex:` patterns of the form
    /// `prefix + (?P<name>\d+|\w+|[a-zA-Z0-9_-]+)` (1 or 2 named capture groups with literal
    /// prefix >= 2 chars and non-empty literal separator between groups) into DevType's structured
    /// parameterized trigger syntax. Any complex regex feature (alternations, quantifiers, custom
    /// character classes, lookarounds, anchors) returns `nil` so it stays skipped with `.regexTrigger`.
    static func translateSimpleRegex(_ rawPattern: String) -> (trigger: String, slotNames: Set<String>)? {
        let pattern = rawPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pattern.isEmpty else { return nil }

        let chars = Array(pattern)
        var index = 0
        var result = ""
        var slotNames: Set<String> = []
        var slotCount = 0

        func scanLiteral() -> String? {
            var literal = ""
            while index < chars.count {
                let c = chars[index]
                if c == "(" {
                    // Only `(?P<name>...)` named capture groups are supported.
                    break
                }
                if c == "\\" {
                    guard index + 1 < chars.count else { return nil }
                    let escaped = chars[index + 1]
                    guard escapableLiteralPunctuation.contains(escaped) else { return nil }
                    literal.append(escaped)
                    index += 2
                    continue
                }
                if regexMetaCharacters.contains(c) {
                    return nil
                }
                literal.append(c)
                index += 1
            }
            return literal
        }

        func mapCaptureBody(_ body: String) -> ParameterizedSlotKind? {
            switch body {
            case "\\d+", "[0-9]+":
                return .digits
            case "\\w+":
                return .word
            case "[a-zA-Z0-9]+", "[A-Za-z0-9]+":
                return .alnum
            case "[a-zA-Z0-9_-]+", "[A-Za-z0-9_-]+", "[a-zA-Z0-9-_]+", "[A-Za-z0-9-_]+":
                return .any
            default:
                return nil
            }
        }

        guard let prefix = scanLiteral(), prefix.count >= ParameterizedTriggerTemplate.minimumPrefixLength else {
            return nil
        }
        result += prefix

        while index < chars.count {
            guard slotCount < ParameterizedTriggerTemplate.maximumSlotCount else { return nil }
            // Expect `(?P<name>body)`
            guard index + 4 < chars.count,
                  chars[index] == "(",
                  chars[index + 1] == "?",
                  chars[index + 2] == "P",
                  chars[index + 3] == "<" else {
                return nil
            }
            index += 4

            let nameStart = index
            while index < chars.count && chars[index] != ">" {
                index += 1
            }
            guard index < chars.count, chars[index] == ">" else { return nil }
            let name = String(chars[nameStart..<index])
            index += 1 // consume '>'

            let bodyStart = index
            while index < chars.count && chars[index] != ")" {
                // Reject nested groups or alternations inside the capture body.
                if chars[index] == "(" || chars[index] == "|" {
                    return nil
                }
                index += 1
            }
            guard index < chars.count, chars[index] == ")" else { return nil }
            let body = String(chars[bodyStart..<index])
            index += 1 // consume ')'

            guard let kind = mapCaptureBody(body) else { return nil }
            result += "{\(name):\(kind.rawValue)}"
            slotNames.insert(name)
            slotCount += 1

            if index < chars.count {
                guard let literalBetween = scanLiteral(), !literalBetween.isEmpty else { return nil }
                result += literalBetween
                // If there are no more capture groups after this trailing literal, reject unless
                // it is strictly a simple literal suffix.
            }
        }

        guard slotCount >= 1 else { return nil }
        guard case .success(let template) = ParameterizedTriggerParser.parse(result) else {
            return nil
        }
        return (template.rawTrigger, slotNames)
    }

    /// Tags DevType's own template engine resolves (`DynamicTemplateEngine` / `MacroRenderer`).
    /// Espanso `uppercase_style` values with no DevType shape (its default `uppercase` maps exactly).
    private static let unadaptedUppercaseStyles: Set<String> = ["capitalize", "capitalize_words"]

    private static let devTypeResolvableTags: Set<String> = [
        "cursor", "clipboard", "date", "time", "calc", "snippet",
        "uuid", "random", "counter", "upper", "lower", "title", "sentence",
        "shell", "script",
    ]

    /// `{{ident}}` / `{{ident.field}}` / `{{ident:arg}}` — no spaces, identifier-shaped.
    private static let espansoVariableRegex = try? NSRegularExpression(
        pattern: "\\{\\{([A-Za-z_][A-Za-z0-9_]*(?:\\.[A-Za-z0-9_]+)*)(?::[^{}]*)?\\}\\}",
        options: []
    )

    /// Accepts a YAML scalar or sequence and normalizes to a trimmed, non-empty string list.
    private static func stringList(_ value: Any?) -> [String] {
        if let single = value as? String {
            let trimmed = single.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [trimmed]
        }
        if let list = value as? [Any] {
            return list.compactMap { $0 as? String }
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        return []
    }

    /// Imports an `image_path` match as an image snippet: the image file is copied
    /// into the attachment store so the snippet survives the original config.
    private static func appendImageSnippets(
        from match: [String: Any],
        groupName: String,
        rawImagePath: String,
        baseDir: URL,
        imageStore: ImageAttachmentStore,
        into snippets: inout [SnippetModel],
        counters: inout Accumulator
    ) throws {
        // A match with no valid trigger can never produce a snippet. Validate
        // that first so image-only/no-trigger input performs zero image I/O.
        let triggers = collectTriggers(from: match)
        let label = (match["label"] as? String) ?? ""
        if triggers.isEmpty {
            counters.skippedEmptyTrigger += 1
            counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: "",
                title: label,
                groupName: groupName,
                severity: .skipped,
                reason: .missingTrigger
            ))
            return
        }
        var validTriggers: [String] = []
        for trigger in triggers {
            let trimmed = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                counters.skippedEmptyTrigger += 1
                counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: "",
                    title: label,
                    groupName: groupName,
                    severity: .skipped,
                    reason: .missingTrigger
                ))
                continue
            }
            guard !SnippetImporter.SnippetImportLimits.isOversized(
                trigger: trimmed,
                replacement: ""
            ) else {
                counters.skippedOversized += 1
                counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: trimmed,
                    title: label.isEmpty ? trimmed : label,
                    groupName: groupName,
                    severity: .skipped,
                    reason: .oversizedItem
                ))
                continue
            }
            validTriggers.append(trimmed)
        }
        guard !validTriggers.isEmpty else { return }

        // §hardening: same confinement as `imports:` — an untrusted config may only
        // pull images from inside its own tree. Absolute paths and `..` escapes used
        // to copy arbitrary user-readable files into the store (an exfiltration
        // primitive); they now count as skipped images like any other failure.
        guard let imageURL = containedURL(rawImagePath, relativeTo: baseDir) else {
            counters.skippedImage += 1
            let primary = validTriggers[0]
            counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: primary,
                title: label.isEmpty ? primary : label,
                groupName: groupName,
                severity: .skipped,
                reason: .imageMissingOrUnsupported
            ))
            return
        }

        let sourceKey = imageURL.standardizedFileURL.resolvingSymlinksInPath().path
        let staged: SnippetImporter.StagedAttachment
        if let cached = counters.stagedAttachmentBySource[sourceKey] {
            staged = cached
        } else {
            try counters.budget.registerFile(imageURL)
            let prepared: ImageAttachmentStore.PreparedImage
            do {
                prepared = try imageStore.prepareImage(from: imageURL)
            } catch {
                counters.skippedImage += 1
                let primary = validTriggers[0]
                counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                    trigger: primary,
                    title: label.isEmpty ? primary : label,
                    groupName: groupName,
                    severity: .skipped,
                    reason: .imageMissingOrUnsupported
                ))
                return
            }
            try counters.budget.consumeBytes(prepared.data.count, from: imageURL)
            staged = SnippetImporter.StagedAttachment(
                token: "devtype-import-stage:\(UUID().uuidString)",
                image: prepared
            )
            counters.stagedAttachmentBySource[sourceKey] = staged
            counters.stagedAttachments.append(staged)
        }

        let word = boolValue(match["word"])
        let leftWord = boolValue(match["left_word"])
        let rightWord = boolValue(match["right_word"])
        let requireWordBoundary = word || leftWord || rightWord
        // §3.8: same metadata translation as the text path.
        let includeApps = stringList(match["apps"])
        let excludeApps = stringList(match["exclude_apps"])
        if !includeApps.isEmpty || !excludeApps.isEmpty { counters.appScopedCount += 1 }
        let tags = stringList(match["search_terms"])

        var uniqueTriggers: [String] = []
        var seenTriggers: Set<String> = []
        for trimmed in validTriggers where seenTriggers.insert(trimmed).inserted {
            uniqueTriggers.append(trimmed)
        }
        guard let primary = uniqueTriggers.first else { return }
        let aliases = Array(uniqueTriggers.dropFirst().prefix(SnippetModel.maxTriggerAliases))
        let title = label.isEmpty ? primary : label
        if uniqueTriggers.count - 1 > aliases.count {
            counters.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: primary,
                title: title,
                groupName: groupName,
                severity: .downgraded,
                reason: .triggerAliasesDropped
            ))
        }
        snippets.append(SnippetModel(
            title: title,
            label: label,
            triggerKeyword: primary,
            triggerAliases: aliases,
            replacementText: "",
            isCaseSensitive: false,
            requireWordBoundary: requireWordBoundary,
            delimiterModeOverride: requireWordBoundary ? .keepDelimiter : nil,
            isPlainText: true,
            enabled: true,
            imagePath: staged.token,
            tags: tags,
            includeApps: includeApps,
            excludeApps: excludeApps
        ))
        counters.snippetCount += 1
        counters.imageCount += 1
    }

    // MARK: - Helpers

    /// `imports:` targets must be YAML match files — anything else is refused
    /// outright rather than parsed opportunistically.
    private static func isImportableYAMLName(_ raw: String) -> Bool {
        let ext = (raw as NSString).pathExtension.lowercased()
        return ext == "yml" || ext == "yaml"
    }

    /// §hardening: resolves an untrusted relative reference (an `imports:` entry or
    /// an Espanso `image_path`) against `root` — the importing file's directory —
    /// and returns `nil` for anything that would read outside it.
    ///
    /// Refused: absolute targets (a leading `/`), and any target whose resolved
    /// standardized location does not sit strictly below `root` (which covers every
    /// surviving `..` after standardization). Symlinks are resolved on both sides
    /// first so a symlinked directory inside the config cannot smuggle a path out.
    /// Plain relative references — including subdirectories — resolve exactly as
    /// they always did.
    private static func containedURL(_ raw: String, relativeTo root: URL) -> URL? {
        containedURL(raw, within: root, relativeTo: root, allowBoundaryItself: false)
    }

    /// Resolves `raw` relative to `base` and verifies that the resolved symlink-free path stays
    /// strictly inside `boundary` (or equals `boundary` when `allowBoundaryItself` is true).
    private static func containedURL(
        _ raw: String,
        within boundary: URL,
        relativeTo base: URL,
        allowBoundaryItself: Bool
    ) -> URL? {
        guard !raw.isEmpty, !raw.hasPrefix("/"), !raw.hasPrefix("\\"), !raw.hasPrefix("~") else {
            return nil
        }

        let boundaryPath = boundary.standardizedFileURL.resolvingSymlinksInPath().path
        let candidate = base.appendingPathComponent(raw).standardizedFileURL
        let candidatePath = candidate.resolvingSymlinksInPath().path

        // Component-wise prefix compare so `/root-evil` can never pass a `/root`
        // check, and the target must stay inside `boundary`.
        let boundaryParts = (boundaryPath as NSString).pathComponents
        let candidateParts = (candidatePath as NSString).pathComponents
        let validDepth = allowBoundaryItself
            ? candidateParts.count >= boundaryParts.count
            : candidateParts.count > boundaryParts.count
        guard validDepth,
              Array(candidateParts.prefix(boundaryParts.count)) == boundaryParts else {
            return nil
        }
        return URL(fileURLWithPath: candidatePath)
    }

    private static func collectTriggers(from match: [String: Any]) -> [String] {
        if let triggers = match["triggers"] as? [Any] {
            return triggers.compactMap { $0 as? String }
        }
        if let trigger = match["trigger"] as? String {
            return [trigger]
        }
        return []
    }

    private static func boolValue(_ value: Any?) -> Bool {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        if let s = value as? String {
            return ["true", "yes", "1"].contains(s.lowercased())
        }
        return false
    }

    private static func isYAMLFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "yml" || ext == "yaml"
    }

    private static func looksLikePackageDirectory(_ url: URL) -> Bool {
        let fm = FileManager.default
        let manifest = url.appendingPathComponent("_manifest.yml")
        let packageYml = url.appendingPathComponent("package.yml")
        let packageYaml = url.appendingPathComponent("package.yaml")
        return fm.fileExists(atPath: manifest.path)
            || fm.fileExists(atPath: packageYml.path)
            || fm.fileExists(atPath: packageYaml.path)
    }

    private static func enclosingPackageRoot(of file: URL, under matchDir: URL) -> URL? {
        // match/packages/<name>/<ver>/...
        let packages = matchDir.appendingPathComponent("packages", isDirectory: true).standardizedFileURL
        let path = file.standardizedFileURL.path
        let packagesPath = packages.path
        guard path.hasPrefix(packagesPath + "/") else { return nil }

        var current = file.deletingLastPathComponent()
        while current.path.hasPrefix(packagesPath) && current.path != packagesPath {
            if looksLikePackageDirectory(current) { return current }
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        return nil
    }

    /// Directory names that carry no meaning for a user-facing group label.
    private static let genericContainerDirectories: Set<String> = [
        "match", "matches", "espanso", "config", "packages", ".config", "yml", "yaml",
    ]

    /// §3.8: the fallback used to be the bare file basename, so `match/work/base.yml` and
    /// `match/home/base.yml` produced the same group name and merged — destructively, once
    /// `SnippetStore.importGroups` replaced the same-named group wholesale (§1.10). Qualify the
    /// name with the parent directory unless that directory is a generic container.
    private static func makeGroupName(for file: URL, packageRoot: URL?) -> String {
        if let packageRoot {
            return packageRoot.lastPathComponent
        }
        let base = file.deletingPathExtension().lastPathComponent
        let parent = file.deletingLastPathComponent().lastPathComponent
        guard !parent.isEmpty,
              parent != "/",
              parent != base,
              !genericContainerDirectories.contains(parent.lowercased())
        else {
            return base
        }
        return "\(parent)/\(base)"
    }

    private static func packageTitle(
        from packageRoot: URL,
        accumulator: inout Accumulator
    ) throws -> String? {
        let rootPath = packageRoot.standardizedFileURL.resolvingSymlinksInPath().path
        if accumulator.inspectedPackageRoots.contains(rootPath) {
            return accumulator.packageTitles[rootPath]
        }
        accumulator.inspectedPackageRoots.insert(rootPath)

        let manifest = packageRoot.appendingPathComponent("_manifest.yml")
        guard FileManager.default.fileExists(atPath: manifest.path) else {
            return nil
        }
        try accumulator.budget.registerFile(manifest)
        guard let data = try SnippetImporter.SnippetImportLimits.boundedSourceData(at: manifest) else {
            accumulator.skippedOversized += 1
            accumulator.diagnostics.append(SnippetImporter.ImportDiagnostic(
                trigger: "",
                title: "_manifest.yml",
                groupName: packageRoot.lastPathComponent,
                severity: .skipped,
                reason: .oversizedItem
            ))
            return nil
        }
        try accumulator.budget.consumeBytes(data.count, from: manifest)
        guard let dict = try? loadYAMLDictionary(data: data) else { return nil }
        if let title = dict["title"] as? String, !title.isEmpty {
            accumulator.packageTitles[rootPath] = title
            return title
        }
        if let name = dict["name"] as? String, !name.isEmpty {
            accumulator.packageTitles[rootPath] = name
            return name
        }
        return nil
    }

    /// Every YAML document an import reads comes through here, match files and package
    /// manifests alike. `BoundedYAML` owns why this is not `Yams.load`.
    private static func loadYAMLDictionary(data: Data) throws -> [String: Any] {
        try BoundedYAML.loadDictionary(data: data)
    }

    // MARK: - Accumulator

    private struct GroupScopeOverlay {
        var includeApps: [String] = []
        var excludeApps: [String] = []
        var includeWindowTitleRegexes: [String] = []
        var excludeWindowTitleRegexes: [String] = []
        var includeExecPatterns: [String] = []
        var excludeExecPatterns: [String] = []

        mutating func appendUnique(
            _ values: [String],
            to keyPath: WritableKeyPath<GroupScopeOverlay, [String]>
        ) {
            for value in values where !self[keyPath: keyPath].contains(value) {
                self[keyPath: keyPath].append(value)
            }
        }
    }

    private struct Accumulator {
        var sourcePath: String
        let budget: SnippetImporter.ResourceBudget
        let imageStore: ImageAttachmentStore
        var visited: Set<String> = []
        var collectedFiles: [CollectedFile] = []
        var globalVars: [String: EspansoVar] = [:]
        var triggerMatchDependencies: [String: Set<String>] = [:]
        var pendingSnippets: [String: [SnippetModel]] = [:]
        var groupScopes: [String: GroupScopeOverlay] = [:]
        var diagnostics: [SnippetImporter.ImportDiagnostic] = []
        var appRuleProposals: [SnippetImporter.AppRuleProposal] = []
        var stagedAttachments: [SnippetImporter.StagedAttachment] = []
        var stagedAttachmentBySource: [String: SnippetImporter.StagedAttachment] = [:]
        var inspectedPackageRoots: Set<String> = []
        var packageTitles: [String: String] = [:]
        var snippetCount = 0
        var imageCount = 0
        var skippedVars = 0
        var skippedForm = 0
        var skippedHtml = 0
        var skippedMarkdown = 0
        var skippedImage = 0
        var skippedRegex = 0
        var skippedEmptyTrigger = 0
        // §3.8
        var markdownAsPlainCount = 0
        var uppercaseStyleNotAdaptedCount = 0
        var appScopedCount = 0
        var skippedOversized = 0
        // §hardening
        var skippedUnsafeImports = 0
        var skippedParseFailed = 0
        var executableCount = 0

        var totalSkipped: Int {
            skippedVars + skippedForm + skippedHtml + skippedMarkdown
                + skippedImage + skippedRegex + skippedEmptyTrigger
                + skippedOversized
                + skippedUnsafeImports + skippedParseFailed
        }

        var groups: [SnippetGroup] {
            pendingSnippets.keys.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                .compactMap { name -> SnippetGroup? in
                    guard let snippets = pendingSnippets[name], !snippets.isEmpty else { return nil }
                    let scope = groupScopes[name]
                    return SnippetGroup(
                        name: name,
                        includeApps: scope?.includeApps ?? [],
                        excludeApps: scope?.excludeApps ?? [],
                        includeWindowTitleRegexes: scope?.includeWindowTitleRegexes ?? [],
                        excludeWindowTitleRegexes: scope?.excludeWindowTitleRegexes ?? [],
                        includeExecPatterns: scope?.includeExecPatterns ?? [],
                        excludeExecPatterns: scope?.excludeExecPatterns ?? [],
                        snippets: snippets
                    )
                }
        }

        func makeResult() -> ImportResult {
            ImportResult(
                groups: groups,
                snippetCount: snippetCount,
                imageCount: imageCount,
                skippedVars: skippedVars,
                skippedForm: skippedForm,
                skippedHtml: skippedHtml,
                skippedMarkdown: skippedMarkdown,
                skippedImage: skippedImage,
                skippedRegex: skippedRegex,
                skippedEmptyTrigger: skippedEmptyTrigger,
                sourcePath: sourcePath,
                markdownAsPlainCount: markdownAsPlainCount,
                uppercaseStyleNotAdaptedCount: uppercaseStyleNotAdaptedCount,
                appScopedCount: appScopedCount,
                skippedOversized: skippedOversized,
                skippedUnsafeImports: skippedUnsafeImports,
                skippedParseFailed: skippedParseFailed,
                executableCount: executableCount,
                diagnostics: diagnostics,
                appRuleProposals: appRuleProposals,
                stagedAttachments: stagedAttachments
            )
        }
    }
}
