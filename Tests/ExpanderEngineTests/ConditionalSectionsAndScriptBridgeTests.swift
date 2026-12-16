import Foundation
import XCTest
@testable import ExpanderEngine

final class ConditionalSectionsAndScriptBridgeTests: XCTestCase {

    // MARK: - Parsing, Rendering & Visibility Dependencies

    func testConditionalSectionParsesRendersAndComputesVisibilityPaths() {
        let template = "Hello %filltext:name=Customer:default=Ada% — "
            + "%fillcond:name=Channel:default=Email%"
            + "%fillbranch:Email%Email: %filltext:name=Email:default=ada@example.com%"
            + "%fillbranch:SMS%Phone: %filltext:name=Phone:default=555-0100%"
            + "%fillcondend%"
        let context = MacroRenderContext(clipboardText: "")

        let probe = MacroRenderer.expand(content: template, context: context)
        XCTAssertTrue(probe.needsFillIn)
        XCTAssertEqual(probe.fillFields.count, 4)

        XCTAssertEqual(probe.fillFields[0].name, "Customer")
        XCTAssertEqual(probe.fillFields[0].visibilityPaths, [])

        XCTAssertEqual(probe.fillFields[1].name, "Channel")
        XCTAssertEqual(probe.fillFields[1].kind, .conditional(options: ["Email", "SMS"]))
        XCTAssertEqual(probe.fillFields[1].defaultValue, "Email")
        XCTAssertEqual(probe.fillFields[1].visibilityPaths, [])

        XCTAssertEqual(probe.fillFields[2].name, "Email")
        XCTAssertEqual(
            probe.fillFields[2].visibilityPaths,
            [[.branchSelected(fieldID: 1, branch: "Email")]]
        )

        XCTAssertEqual(probe.fillFields[3].name, "Phone")
        XCTAssertEqual(
            probe.fillFields[3].visibilityPaths,
            [[.branchSelected(fieldID: 1, branch: "SMS")]]
        )

        let defaults = Dictionary(uniqueKeysWithValues: probe.fillFields.map { ($0.id, $0.defaultValue) })
        XCTAssertTrue(probe.fillFields[2].isVisible(for: [:], defaults: defaults))
        XCTAssertFalse(probe.fillFields[3].isVisible(for: [:], defaults: defaults))
        XCTAssertFalse(probe.fillFields[2].isVisible(for: [1: "SMS"], defaults: defaults))
        XCTAssertTrue(probe.fillFields[3].isVisible(for: [1: "SMS"], defaults: defaults))

        let emailExpanded = MacroRenderer.expand(
            content: template,
            fillValues: [0: "Grace", 1: "Email", 2: "grace@example.com", 3: "555-9999"],
            context: context
        )
        XCTAssertEqual(emailExpanded.text, "Hello Grace — Email: grace@example.com")

        let smsExpanded = MacroRenderer.expand(
            content: template,
            fillValues: [0: "Grace", 1: "SMS", 2: "grace@example.com", 3: "555-9999"],
            context: context
        )
        XCTAssertEqual(smsExpanded.text, "Hello Grace — Phone: 555-9999")

        let smsPreview = MacroRenderer.preview(
            content: template,
            fillValues: [0: "Grace", 1: "SMS", 2: "grace@example.com", 3: "555-9999"],
            context: context
        )
        XCTAssertEqual(smsPreview.text, smsExpanded.text)
        XCTAssertNil(smsPreview.fieldRanges[2])
        let nsPreview = smsPreview.text as NSString
        XCTAssertEqual(smsPreview.fieldRanges[3]?.map { nsPreview.substring(with: $0) }, ["555-9999"])
    }

    func testNestedConditionalAndOptionalPartVisibilityDisjunction() {
        let template = "%fillpart:name=IncludeDetails:default=yes%"
            + "%fillcond:name=Kind:default=Bug%"
            + "%fillbranch:Bug%Bug #%filltext:name=Ticket:default=101% (%filltext:name=Shared:default=A%)"
            + "%fillbranch:Feature%Feature: %filltext:name=Shared:default=B%"
            + "%fillcondend%"
            + "%fillpartend%"
        let context = MacroRenderContext(clipboardText: "")
        let probe = MacroRenderer.expand(content: template, context: context)
        XCTAssertEqual(probe.fillFields.count, 4)

        let defaults = Dictionary(uniqueKeysWithValues: probe.fillFields.map { ($0.id, $0.defaultValue) })
        let ticket = probe.fillFields[2]
        let shared = probe.fillFields[3]

        XCTAssertTrue(ticket.isVisible(for: [0: "yes", 1: "Bug"], defaults: defaults))
        XCTAssertFalse(ticket.isVisible(for: [0: "yes", 1: "Feature"], defaults: defaults))
        XCTAssertFalse(ticket.isVisible(for: [0: "no", 1: "Bug"], defaults: defaults))

        // Shared appears in both Bug and Feature branches under IncludeDetails.
        XCTAssertTrue(shared.isVisible(for: [0: "yes", 1: "Bug"], defaults: defaults))
        XCTAssertTrue(shared.isVisible(for: [0: "yes", 1: "Feature"], defaults: defaults))
        XCTAssertFalse(shared.isVisible(for: [0: "no", 1: "Feature"], defaults: defaults))
    }

    func testConditionalPreviewAndSpeechRenderActiveDefaultBranch() {
        let template = "Reply: %fillcond:name=Tone:default=Formal%"
            + "%fillbranch:Casual%Hey there!"
            + "%fillbranch:Formal%Dear Customer,"
            + "%fillcondend%"

        XCTAssertEqual(MacroPreview.render(template), "Reply: Dear Customer,")
        XCTAssertEqual(SpeechMacroRenderer(labels: .init()).render(template), "Reply: Dear Customer,")
    }

    func testFillInBuilderGeneratesLocatesAndValidatesConditionalSections() throws {
        let spec = FillInSpec(
            kind: .conditional,
            name: "Mode",
            defaultValue: "Short",
            branches: [
                FillInBranch(label: "Short", content: "Brief reply"),
                FillInBranch(label: "Detailed", content: "Full report")
            ]
        )
        let token = try spec.buildToken()
        XCTAssertEqual(
            token,
            // The builder lists every branch in the header; the parser also accepts a header that
            // lists only the default and infers the rest from the `%fillbranch:` labels.
            "%fillcond:name=Mode:Short:Detailed:default=Short%%fillbranch:Short%Brief reply%fillbranch:Detailed%Full report%fillcondend%"
        )

        let document = "Prefix \(token) Suffix"
        let cursorOffset = ("Prefix " as NSString).length + 10
        let located = FillInBuilder.locateToken(in: document, caretUTF16: cursorOffset)
        XCTAssertNotNil(located)
        XCTAssertEqual(located?.spec.kind, .conditional)
        XCTAssertEqual(located?.spec.name, "Mode")
        XCTAssertEqual(located?.spec.defaultValue, "Short")
        XCTAssertEqual(located?.spec.branches, spec.branches)

        for marker in ["%fillcond:", "%fillbranch:", "%fillcondend%", "%fillpart:", "%fillpartend%"] {
            XCTAssertTrue(FillInBuilder.reservedContentMarkers.contains(marker), marker)
        }
        let nested = FillInSpec(
            kind: .conditional,
            name: "Bad",
            defaultValue: "A",
            branches: [FillInBranch(label: "A", content: "Nested %fillcondend%")]
        )
        XCTAssertFalse(FillInBuilder.contentIsRepresentable(nested.branches[0].content))
        XCTAssertThrowsError(try nested.buildToken())
    }

    // MARK: - Branch-Aware Script Filtering & Trust Preservation

    func testActiveScriptCommandsAndInputsRespectBranchesAndPreserveTrustHash() throws {
        let template = "%filltext:name=Repo:default=devtype% "
            + "%fillcond:name=Action:default=Status%"
            + "%fillbranch:Status%Status: %shell:echo status% (%filltext:name=Branch:default=main%)"
            + "%fillbranch:Log%Log: {{shell:echo log}} (%filltext:name=Limit:default=5%)"
            + "%fillbranch:None%No script here"
            + "%fillcondend%"

        let plan = ScriptMacroExtractor.executionPlan(ownContent: template, nestedResolved: template)
        guard case .run(let approvedCommands) = plan else {
            return XCTFail("Expected .run with both branch commands, got \(plan)")
        }
        XCTAssertEqual(approvedCommands.count, 2)

        // Trust hash covers every command in the snippet regardless of branch selection.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cond-script-trust-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ledger = ScriptTrustLedger(fileURL: dir.appendingPathComponent("ledger.json"))
        let snippetID = UUID()
        try ledger.approve(snippetID: snippetID, content: template)
        let hash = try XCTUnwrap(ScriptMacroExtractor.contentHash(for: approvedCommands))
        XCTAssertTrue(ledger.isApproved(snippetID: snippetID, contentHash: hash))

        // Status branch executes only `echo status` and exposes only active visible fill-ins.
        let statusExec = EventTapEngine.activeScriptExecution(
            for: template,
            approvedCommands: approvedCommands,
            fillValues: [0: "DevType", 1: "Status", 2: "feature/x", 3: "25"]
        )
        XCTAssertEqual(statusExec.commands, [ScriptCommandDescriptor(kind: .shell, command: "echo status", syntax: .textExpander)])
        XCTAssertEqual(statusExec.fillInputs["Repo"], "DevType")
        XCTAssertEqual(statusExec.fillInputs["Action"], "Status")
        XCTAssertEqual(statusExec.fillInputs["Branch"], "feature/x")
        XCTAssertNil(statusExec.fillInputs["Limit"])

        // Log branch executes only `echo log` (mustache syntax) and hides Branch.
        let logExec = EventTapEngine.activeScriptExecution(
            for: template,
            approvedCommands: approvedCommands,
            fillValues: [0: "DevType", 1: "Log", 2: "feature/x", 3: "25"]
        )
        XCTAssertEqual(logExec.commands, [ScriptCommandDescriptor(kind: .shell, command: "echo log", syntax: .mustache)])
        XCTAssertEqual(logExec.fillInputs["Limit"], "25")
        XCTAssertNil(logExec.fillInputs["Branch"])

        // None branch executes zero commands.
        let noneExec = EventTapEngine.activeScriptExecution(
            for: template,
            approvedCommands: approvedCommands,
            fillValues: [0: "DevType", 1: "None"]
        )
        XCTAssertTrue(noneExec.commands.isEmpty)
    }

    // MARK: - ScriptMacroRunner Fill-In Bridge

    func testFillEnvironmentKeySanitizationAndPayloadBounds() {
        XCTAssertEqual(ScriptMacroRunner.fillEnvironmentKey(for: "Customer Name"), "DEVTYPE_FILL_CUSTOMER_NAME")
        XCTAssertEqual(ScriptMacroRunner.fillEnvironmentKey(for: "ticket-id #1"), "DEVTYPE_FILL_TICKET_ID_1")
        // A name with no ASCII alphanumerics has no safe key; the source documents `nil` here.
        XCTAssertNil(ScriptMacroRunner.fillEnvironmentKey(for: "  !!!  "))

        let oversized = ["Payload": String(repeating: "x", count: 1_024)]
        let envTooLarge = ScriptMacroRunner.buildFillPayload(from: oversized, maxEnvBytes: 256, maxStdinBytes: 4_096)
        guard case .failure(.inputTooLarge(let envLimit)) = envTooLarge else {
            return XCTFail("Expected .inputTooLarge for env budget, got \(envTooLarge)")
        }
        XCTAssertEqual(envLimit, 256)

        let stdinTooLarge = ScriptMacroRunner.buildFillPayload(from: oversized, maxEnvBytes: 4_096, maxStdinBytes: 128)
        guard case .failure(.inputTooLarge(let stdinLimit)) = stdinTooLarge else {
            return XCTFail("Expected .inputTooLarge for stdin budget, got \(stdinTooLarge)")
        }
        XCTAssertEqual(stdinLimit, 128)
    }

    func testShellScriptReceivesFillValuesViaEnvAndStdinWithoutInterpolation() throws {
        let metacharValue = #"$(echo pwned) `uname` 'single' "double" \n end"#
        let inputs = [
            "User Name": metacharValue,
            "Mode": "Deploy"
        ]

        // Read both sanitized env var and JSON stdin; command string itself contains no interpolated value.
        let command = ScriptCommandDescriptor(
            kind: .shell,
            command: #"printf '%s|%s' "$DEVTYPE_FILL_USER_NAME" "$(cat)""#,
            syntax: .textExpander
        )
        let result = ScriptMacroRunner.runSync(command, timeout: 2.0, fillInputs: inputs)
        guard case .success(let output) = result else {
            return XCTFail("Expected script success, got \(result)")
        }

        let parts = output.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(String(parts[0]), metacharValue)

        let jsonData = Data(String(parts[1]).utf8)
        let decoded = try JSONSerialization.jsonObject(with: jsonData) as? [String: String]
        XCTAssertEqual(decoded, inputs)
    }
}
