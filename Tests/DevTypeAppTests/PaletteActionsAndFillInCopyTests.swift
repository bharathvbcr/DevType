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
