import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

final class PaletteActionsAndFillInCopyTests: XCTestCase {

    // MARK: - InlineSearchPanel.availableActions

    func testOrdinarySnippetExposesFullActionSetInInsertMode() {
        let snippet = SnippetModel(title: "Greeting", triggerKeyword: ";hi", replacementText: "Hello")
        XCTAssertEqual(
            InlineSearchPanel.availableActions(for: snippet, mode: .insert, isSpeechEnabled: true),
            [.expand, .copy, .readAloud, .togglePin, .edit, .duplicate, .delete]
        )
        XCTAssertEqual(
            InlineSearchPanel.availableActions(for: snippet, mode: .insert, isSpeechEnabled: false),
            [.expand, .copy, .togglePin, .edit, .duplicate, .delete]
        )
    }

    func testOrdinarySnippetOmitsExpandInCopyMode() {
        let snippet = SnippetModel(title: "Greeting", triggerKeyword: ";hi", replacementText: "Hello")
        XCTAssertEqual(
            InlineSearchPanel.availableActions(for: snippet, mode: .copy, isSpeechEnabled: true),
            [.copy, .readAloud, .togglePin, .edit, .duplicate, .delete]
        )
    }

    func testImageAndAITransformSnippetsOmitReadAloud() {
        let imageSnippet = SnippetModel(
            title: "Diagram",
            triggerKeyword: ";img",
            replacementText: "",
            imagePath: "diagram.png"
        )
        XCTAssertFalse(
            InlineSearchPanel.availableActions(for: imageSnippet, mode: .insert, isSpeechEnabled: true)
                .contains(.readAloud)
        )
        let aiSnippet = SnippetModel(
            title: "Polish",
            triggerKeyword: ";pol",
            replacementText: "",
            aiTransform: "rewrite"
        )
        XCTAssertFalse(
            InlineSearchPanel.availableActions(for: aiSnippet, mode: .insert, isSpeechEnabled: true)
                .contains(.readAloud)
        )
    }

    func testNonSpokenSnippetsOmitReadAloudWhileSpeakableAndResolvedNestedSnippetsKeepIt() {
        let coordinator = SpeechSynthesisCoordinator(
            admissionGate: SpeechSynthesisAdmissionGate(isSecureContext: { false }),
            snippetLookup: { abbreviation in
                switch abbreviation {
                case "sig":
                    return "Best regards from DevType"
                case "silent":
                    return "%shell:echo hi%"
                default:
                    return nil
                }
            },
            isEnabledProvider: { true }
        )
        let controller = VoiceSpeechController(
            coordinator: coordinator,
            hudProvider: { nil },
            isEnabledProvider: { true },
            activityPublisher: { _ in }
        )

        let nonSpokenSnippets = [
            SnippetModel(title: "Shell", triggerKeyword: ";sh", replacementText: "%shell:echo hi%"),
            SnippetModel(title: "Script", triggerKeyword: ";sc", replacementText: "%script:run.sh%"),
            SnippetModel(title: "Mustache Cursor", triggerKeyword: ";mc", replacementText: "{{cursor}}"),
            SnippetModel(title: "Percent Cursor", triggerKeyword: ";pc", replacementText: "%|"),
            SnippetModel(title: "Key", triggerKeyword: ";k", replacementText: "%key:return%"),
            SnippetModel(
                title: "Rule",
                triggerKeyword: ";hr",
                replacementText: "---",
                isPlainText: false,
                contentFormat: .markdown
            ),
            SnippetModel(title: "Silent Nested", triggerKeyword: ";sn", replacementText: "%snippet:silent%"),
            SnippetModel(title: "Whitespace", triggerKeyword: ";ws", replacementText: "   \n\t  ")
        ]

        for snippet in nonSpokenSnippets {
            XCTAssertFalse(
                controller.hasSpeakableText(for: snippet),
                "Expected hasSpeakableText == false for \(snippet.title)"
            )
            XCTAssertFalse(
                InlineSearchPanel.availableActions(
                    for: snippet,
                    mode: .insert,
                    isSpeechEnabled: true,
                    speechController: controller
                ).contains(.readAloud),
                "Expected .readAloud omitted in insert mode for \(snippet.title)"
            )
            XCTAssertFalse(
                InlineSearchPanel.availableActions(
                    for: snippet,
                    mode: .copy,
                    isSpeechEnabled: true,
                    speechController: controller
                ).contains(.readAloud),
                "Expected .readAloud omitted in copy mode for \(snippet.title)"
            )
        }

        let speakableMarkdown = SnippetModel(
            title: "Greeting",
            triggerKeyword: ";md",
            replacementText: "**Hello** DevType",
            isPlainText: false,
            contentFormat: .markdown
        )
        let resolvedNested = SnippetModel(
            title: "Nested Sig",
            triggerKeyword: ";ns",
            replacementText: "%snippet:sig%"
        )

        for snippet in [speakableMarkdown, resolvedNested] {
            XCTAssertTrue(
                controller.hasSpeakableText(for: snippet),
                "Expected hasSpeakableText == true for \(snippet.title)"
            )
            XCTAssertTrue(
                InlineSearchPanel.availableActions(
                    for: snippet,
                    mode: .insert,
                    isSpeechEnabled: true,
                    speechController: controller
                ).contains(.readAloud),
                "Expected .readAloud present for \(snippet.title)"
            )
        }
    }

    func testSecretSnippetNeverExposesEditDuplicateOrDelete() {
        let secret = SnippetModel(
            title: "API Key",
            triggerKeyword: ";key",
            replacementText: "",
            isSecret: true
        )
        XCTAssertEqual(
            InlineSearchPanel.availableActions(for: secret, mode: .insert),
            [.expand, .copy]
        )
        XCTAssertEqual(
            InlineSearchPanel.availableActions(for: secret, mode: .copy),
            [.copy]
        )
        XCTAssertEqual(
            InlineSearchPanel.availableActions(for: secret, mode: .copySecrets),
            [.copy]
        )
    }

    // MARK: - SecretMenuFlow.resolveForCopy with fill-in macros

    func testResolveForCopyReturnsNeedsFillInBeforeEmptyCheckAndResolvesWithValues() {
        let snippet = SnippetModel(
            title: "Email intro",
            triggerKeyword: ";intro",
            replacementText: "Hi %filltext:name=Recipient%, welcome to %filltext:name=Team:default=DevType%!"
        )
        let context = MacroRenderContext(clipboardText: "")

        let initial = SecretMenuFlow.resolveForCopy(
            snippet,
            clipboardText: "",
            lookup: { _ in nil },
            renderContext: context
        )
        guard case .failure(.needsFillIn(let fields)) = initial else {
            return XCTFail("Expected .failure(.needsFillIn), got \(initial)")
        }
        XCTAssertEqual(fields.count, 2)
        XCTAssertEqual(fields[0].name, "Recipient")
        XCTAssertEqual(fields[1].name, "Team")

        let resolved = SecretMenuFlow.resolveForCopy(
            snippet,
            clipboardText: "",
            lookup: { _ in nil },
            fillValues: [fields[0].id: "Ada", fields[1].id: "Platform"],
            renderContext: context
        )
        XCTAssertEqual(resolved, .success(.plainText("Hi Ada, welcome to Platform!")))
    }

    func testResolveForCopyStillReturnsEmptySnippetForGenuinelyEmptyBody() {
        let snippet = SnippetModel(
            title: "Blank",
            triggerKeyword: ";blank",
            replacementText: ""
        )
        let result = SecretMenuFlow.resolveForCopy(
            snippet,
            clipboardText: "",
            lookup: { _ in nil }
        )
        XCTAssertEqual(result, .failure(.emptySnippet))
    }

    func testResolveForCopyNeverRunsFillInMacrosOnSecrets() {
        let secret = SnippetModel(
            title: "Literal Token",
            triggerKeyword: ";tok",
            replacementText: "",
            isSecret: true
        )
        let backing = InMemorySecretBackingStore()
        let store = SecretStore(backing: backing)
        let literal = "sec_%filltext:name=NotAMacro%"
        XCTAssertNoThrow(try store.store(literal, for: secret.id).get())

        let result = SecretMenuFlow.resolveForCopy(
            secret,
            secretStore: store,
            clipboardText: "",
            lookup: { _ in nil }
        )
        XCTAssertEqual(result, .success(.secret(literal)))
    }
}
