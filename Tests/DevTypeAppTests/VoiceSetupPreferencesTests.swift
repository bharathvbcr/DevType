import AppKit
import ExpanderEngine
import XCTest
@testable import DevTypeAppCore

/// The Dictation Setup card and the controls it points at. Everything outside the pane is faked:
/// no prompt, microphone, Keychain item or System Settings pane is touched.
@MainActor
final class VoiceSetupPreferencesTests: XCTestCase {
    private typealias Asset = VoiceSetupReadiness.EngineAsset

    private var previousLanguage: AppLanguage = .system
    private var loc: LocalizationManager { .shared }

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
        previousLanguage = LocalizationManager.shared.language
        LocalizationManager.shared.language = .en
    }

    override func tearDown() {
        LocalizationManager.shared.language = previousLanguage
        super.tearDown()
    }

    // MARK: Mapping

    func testAppleSpeechStatesMapToOneSetupState() {
        let cases: [(state: AppleSpeechReadinessDisplayState, expected: Asset)] = [
            (.ready, .ready),
            (.checking, .checking),
            (.needsPermission, .checking),
            (.denied, .checking),
            (.restricted, .checking),
            (.needsDownload, .needsDownload),
            (.downloading, .downloading),
            (.temporarilyUnavailable, .temporarilyUnavailable),
            (.onDeviceUnavailable, .unavailable),
            (.buildLacksSpeechAnalyzer, .unavailable)
        ]
        for (state, expected) in cases {
            XCTAssertEqual(Asset(apple: state, isInstalling: false), expected, "\(state)")
        }
        XCTAssertEqual(Asset(apple: .needsDownload, isInstalling: true), .downloading)
    }

    func testWhisperStateNamesTheWrongModelBeforeTheMissingFile() {
        XCTAssertEqual(Asset(whisper: nil, isDownloading: false, fit: .matches), .checking)
        XCTAssertEqual(Asset(whisper: .missing, isDownloading: false, fit: .matches), .needsModel)
        XCTAssertEqual(Asset(whisper: .digestMismatch, isDownloading: false, fit: .matches), .needsModel)
        XCTAssertEqual(Asset(whisper: .missing, isDownloading: true, fit: .matches), .downloading)
        XCTAssertEqual(
            Asset(whisper: .missing, isDownloading: false, fit: .englishOnlyForOtherLanguage),
            .needsMultilingualModel
        )
        XCTAssertEqual(Asset(whisper: .missing, isDownloading: false, fit: .englishOnlyForAutoDetect), .needsModel)
    }

    func testGeminiNeedsAKeyThenConsent() {
        XCTAssertEqual(Asset(gemini: .missing, hasConsent: true), .needsKey)
        XCTAssertEqual(Asset(gemini: .unavailable, hasConsent: true), .keychainUnavailable)
        XCTAssertEqual(Asset(gemini: .configured, hasConsent: false), .needsConsent)
        XCTAssertEqual(Asset(gemini: .configured, hasConsent: true), .ready)
    }

    func testWhisperLanguageFit() {
        let korean = Locale(identifier: "ko_KR")
        func fit(_ model: String, _ language: DictationLanguage) -> WhisperLanguageFit {
            WhisperLanguageFit.resolve(modelID: model, language: language, systemLocale: korean)
        }
        XCTAssertEqual(fit("base.en", .locale("en-US")), .matches)
        XCTAssertEqual(fit("base.en", .locale("ja-JP")), .englishOnlyForOtherLanguage)
        XCTAssertEqual(fit("base.en", .system), .englishOnlyForOtherLanguage)
        XCTAssertEqual(fit("base.en", .auto), .englishOnlyForAutoDetect)
        XCTAssertEqual(fit("base", .locale("ja-JP")), .matches)
        XCTAssertEqual(fit("not-a-model", .locale("ja-JP")), .matches)
    }

    /// A stored choice and an already downloaded default are both somebody's working set-up.
    func testFirstWhisperModelIsStoredOnlyWhenNothingWasChosen() {
        func initial(stored: String?, onDisk: Bool, _ language: DictationLanguage) -> String? {
            WhisperSetupPolicy.initialModelID(
                storedModelID: stored,
                isDefaultModelOnDisk: onDisk,
                language: language
            )
        }
        XCTAssertEqual(initial(stored: nil, onDisk: false, .locale("ja-JP")), "base")
        XCTAssertEqual(initial(stored: nil, onDisk: false, .locale("en-US")), "base.en")
        XCTAssertNil(initial(stored: "tiny.en", onDisk: false, .locale("ja-JP")))
        XCTAssertNil(initial(stored: nil, onDisk: true, .locale("ja-JP")))
    }

    func testWhisperModelManagerStaysReachableForOtherEngines() {
        func shows(_ engine: TranscriptionEngine, downloading: Bool = false, onDisk: Bool = false) -> Bool {
            WhisperSetupPolicy.showsModelManager(engine: engine, isDownloading: downloading, hasModelsOnDisk: onDisk)
        }
        XCTAssertTrue(shows(.whisperLocal))
        XCTAssertFalse(shows(.gemini))
        XCTAssertTrue(shows(.gemini, downloading: true), "Cancel must stay reachable")
        XCTAssertTrue(shows(.appleSpeech, onDisk: true), "Delete must stay reachable")
    }

    // MARK: Presentation

    private func present(
        asset: Asset = .ready,
        shortcut: VoiceSetupReadiness.ShortcutState = .ok,
        canDeliverText: Bool = true
    ) -> VoiceSetupPresentation {
        VoiceSetupPresentation.make(
            .resolve(
                engine: .whisperLocal,
                microphone: .authorized,
                speech: .authorized,
                liveRecognitionRequested: false,
                engineAsset: asset,
                shortcutState: shortcut,
                canDeliverText: canDeliverText
            ),
            names: .init(engine: "Engine", language: "Japanese", whisperModel: "Base (English)"),
            loc: loc
        )
    }

    func testReadyShowsNoSteps() {
        let ready = present()
        XCTAssertEqual(ready.headline, "Ready to dictate with Engine")
        XCTAssertNil(ready.engineStep)
        XCTAssertNil(ready.textDeliveryStep)
        XCTAssertNil(ready.shortcutStep)
    }

    func testEachUnmetEngineStateOffersTheActionThatFixesIt() {
        for asset in Asset.allCases {
            let step = present(asset: asset).engineStep
            let expected: VoiceSetupPresentation.Action?
            switch asset {
            case .ready, .checking:
                XCTAssertNil(step, asset.rawValue)
                continue
            case .downloading: expected = nil
            case .needsModel: expected = .downloadWhisperModel
            case .needsMultilingualModel: expected = .useMultilingualWhisperModel
            case .needsDownload: expected = .installAppleSpeech
            case .needsKey: expected = .enterAPIKey
            case .needsConsent: expected = .reviewConsent
            case .keychainUnavailable, .temporarilyUnavailable: expected = .tryAgain
            case .unavailable: expected = .chooseEngine
            }
            XCTAssertEqual(step?.action, expected, asset.rawValue)
            XCTAssertFalse(step?.text.isEmpty ?? true, asset.rawValue)
            XCTAssertFalse(step?.text.contains("prefs.") ?? true, asset.rawValue)
        }
    }

    func testOneMissingPermissionIsNotListedTwice() {
        let both = present(shortcut: .needsEventTap, canDeliverText: false)
        XCTAssertEqual(both.textDeliveryStep?.action, .fixPermissions)
        XCTAssertNil(both.shortcutStep)
        XCTAssertEqual(present(shortcut: .needsEventTap).shortcutStep?.action, .fixPermissions)
        XCTAssertEqual(present(shortcut: .unbound).shortcutStep?.action, .chooseShortcut)
        XCTAssertEqual(present(shortcut: .disabledGlobally).shortcutStep?.action, .turnOnShortcuts)
    }

    func testEverySetupStringResolvesInEveryLanguage() {
        var keys = VoiceSetupPresentation.Action.allCases.map(\.titleKey)
        keys += MicrophoneLevelTester.Outcome.allCases.compactMap { VoiceMicrophoneTestRow.resultKey(for: $0) }
        keys += [
            "prefs.voice.setup.headline.ready", "prefs.voice.setup.headline.checking",
            "prefs.voice.setup.headline.needsAction", "prefs.voice.setup.headline.blocked",
            "prefs.voice.mic.input", "prefs.voice.mic.inputUnnamed", "prefs.voice.mic.level",
            "prefs.voice.mic.speakNow", "prefs.voice.mic.test", "prefs.voice.mic.stop", "prefs.voice.mic.openSound",
            "prefs.voice.gemini.notSaved", "prefs.voice.gemini.savedUnverified",
            "prefs.voice.gemini.saveAnyway", "prefs.voice.gemini.getKey",
            "prefs.voice.speechModels.status.englishOnly", "prefs.voice.speechModels.detail.onDeviceUnavailable",
            "prefs.voice.whisper.englishOnly.autoDetect",
            "permission.voice.restricted", "permission.voice.speech.required",
            "permission.voice.speech.previewOnly", "permission.voice.speech.unused"
        ]
        for language in AppLanguage.concreteCases {
            let table = LocalizationManager.stringTable(for: language)
            for key in keys {
                XCTAssertNotNil(table[key], "\(language.rawValue) missing \(key)")
            }
        }
    }

    // MARK: Rows

    func testStepRowShowsItsActionAndDisappearsWhenDone() {
        let row = VoiceSetupStepRow(frame: .zero)
        XCTAssertTrue(row.isHidden)
        var performed: [VoiceSetupPresentation.Action] = []
        row.onAction = { performed.append($0) }

        row.present(.init(text: "Gemini needs a key.", action: .enterAPIKey), loc: loc)
        XCTAssertFalse(row.isHidden)
        XCTAssertEqual(row.textForTesting, "Gemini needs a key.")
        XCTAssertEqual(row.button.accessibilityLabel(), loc.s("prefs.voice.setup.action.enterKey"))
        XCTAssertEqual(row.button.accessibilityHelp(), "Gemini needs a key.")
        press(row.button)
        XCTAssertEqual(performed, [.enterAPIKey])

        row.present(.init(text: "Downloading", action: nil), loc: loc)
        XCTAssertTrue(row.button.isHiddenOrHasHiddenAncestor)
        XCTAssertFalse(row.isHidden)
        row.present(nil, loc: loc)
        XCTAssertTrue(row.isHidden)
    }

    func testMicrophoneRowOffersATestOnlyWhenOneCouldRun() {
        let row = VoiceMicrophoneTestRow(loc: loc)
        row.update(device: .device(name: "Desk Mic"), canTest: true)
        XCTAssertEqual(row.deviceTextForTesting, "Microphone in use: Desk Mic")
        XCTAssertFalse(row.testButton.isHidden)
        row.update(device: .device(name: "Desk Mic"), canTest: false)
        XCTAssertTrue(row.testButton.isHidden)
        row.update(device: .none, canTest: true)
        XCTAssertTrue(row.testButton.isHidden)
        XCTAssertFalse(row.soundSettingsButton.isHidden)

        row.present(.testing)
        row.update(device: .none, canTest: false)
        XCTAssertFalse(row.testButton.isHidden, "Stop must never disappear while the microphone is open")
        XCTAssertFalse(row.meter.isHidden)
        XCTAssertEqual(row.meter.accessibilityLabel(), loc.s("prefs.voice.mic.level"))
        row.showLevel(1)
        XCTAssertEqual(row.meter.fraction, 1, accuracy: 0.001)
        row.present(.finished(.silent))
        XCTAssertTrue(row.meter.isHidden)
        XCTAssertEqual(row.resultText, loc.s("prefs.voice.mic.result.silent"))
    }

    // MARK: Pane

    /// What the pane asked its surroundings to do.
    private final class World {
        var status = VoicePermissionStatus(microphone: .authorized, speechRecognition: .authorized)
        var shortcut = VoiceSetupReadiness.ShortcutState.ok
        var isDictating = false
        var openedSoundSettings = 0
        var openedRecovery = 0
        var openedURLs: [URL] = []
        var storedKey: String?
        var saveError: Error?
        var requested: [PermissionKind] = []
        var isVoiceOverRunning = false
        /// What VoiceOver was told before a test, and how long it takes to say it.
        var spokenBeforeTest: [String] = []
        var speech: @MainActor () async -> Void = {}
    }

    private func makePane(
        _ world: World,
        validation: APIKeyValidationResult = .rateLimited,
        test: @escaping @Sendable (@escaping @Sendable (Float) -> Void) async -> MicrophoneLevelTester.Outcome
            = { _ in .heard }
    ) -> VoicePreferencesViewController {
        let environment = VoiceSetupEnvironment(
            permissionStatus: { world.status },
            requestPermission: { world.requested.append($0) },
            openPrivacySettings: { _, completion in completion(true) },
            openSoundSettings: { world.openedSoundSettings += 1 },
            inputDevice: { .device(name: "Desk Mic") },
            runMicrophoneTest: test,
            isVoiceOverRunning: { world.isVoiceOverRunning },
            announceBeforeListening: { message in
                world.spokenBeforeTest.append(message)
                await world.speech()
            },
            isDictationActive: { world.isDictating },
            shortcutState: { world.shortcut },
            canDeliverText: { true },
            openPermissionRecovery: { world.openedRecovery += 1 },
            readGeminiKey: { world.storedKey.map { .available($0) } ?? .missing },
            saveGeminiKey: { key in
                if let error = world.saveError { throw error }
                world.storedKey = key
            },
            deleteGeminiKey: { world.storedKey = nil },
            validateGeminiKey: { _ in validation },
            openURL: { world.openedURLs.append($0) }
        )
        let pane = VoicePreferencesViewController(
            operationCenter: AsyncOperationCenter(),
            setupEnvironment: environment
        )
        pane.statusAnnouncer = PreferencesStatusAnnouncer { _, _ in }
        _ = pane.view
        pane.reload()
        return pane
    }

    private func press(_ button: NSButton, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(button.isEnabled, "disabled", file: file, line: line)
        guard let action = button.action else { return XCTFail("no action", file: file, line: line) }
        XCTAssertTrue(NSApplication.shared.sendAction(action, to: button.target, from: button), file: file, line: line)
    }

    private func waitUntil(
        _ message: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async throws {
        for _ in 0..<1_000 where !condition() {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertTrue(condition(), message, file: file, line: line)
    }

    private func enterDraft(_ text: String, in pane: VoicePreferencesViewController) {
        pane.geminiAPIKeyField.stringValue = text
        pane.controlTextDidChange(Notification(
            name: NSControl.textDidChangeNotification,
            object: pane.geminiAPIKeyField
        ))
    }

    func testPermissionRowsAskOnlyForWhatIsStillMissing() async throws {
        let world = World()
        world.status = VoicePermissionStatus(microphone: .notDetermined, speechRecognition: .authorized)
        let pane = makePane(world)
        defer { pane.retireLiveOperations() }
        let request = try XCTUnwrap(pane.voicePermissionsSection.requestButtonForTesting(.microphone))
        XCTAssertFalse(request.isHidden)
        press(request)
        try await waitUntil("the button must request") { !world.requested.isEmpty }
        XCTAssertEqual(world.requested, [.microphone])
        XCTAssertTrue(pane.voiceMicrophoneRow.testButton.isHidden)

        world.status.microphone = .restricted
        pane.reload()
        XCTAssertTrue(request.isHidden, "Nothing here can lift a restriction")
        XCTAssertFalse(pane.voicePermissionsSection.settingsButtonForTesting(.microphone)?.isHidden == false)

        world.status.microphone = .authorized
        pane.reload()
        XCTAssertFalse(pane.voiceMicrophoneRow.testButton.isHidden)
    }

    func testShortcutNoticeAppearsInBothCardsAndOnlyWhenTheShortcutIsDead() {
        let world = World()
        let pane = makePane(world)
        defer { pane.retireLiveOperations() }
        XCTAssertTrue(pane.voiceShortcutNoticeRow.isHidden)
        XCTAssertTrue(pane.voiceShortcutStepRow.isHidden)

        world.shortcut = .needsEventTap
        pane.reload()
        XCTAssertFalse(pane.voiceShortcutNoticeRow.isHidden)
        XCTAssertFalse(pane.voiceShortcutStepRow.isHidden)
        press(pane.voiceShortcutNoticeRow.button)
        XCTAssertEqual(world.openedRecovery, 1)
    }

    func testMicrophoneTestRunsShowsItsVerdictAndCanRunAgain() async throws {
        let world = World()
        let pane = makePane(world)
        defer { pane.retireLiveOperations() }
        var announced: [String] = []
        pane.statusAnnouncer = PreferencesStatusAnnouncer { message, _ in announced.append(message) }

        press(pane.voiceMicrophoneRow.testButton)
        XCTAssertEqual(pane.voiceMicrophoneRow.state, .testing)
        XCTAssertTrue(announced.isEmpty, "VoiceOver must not talk into the open microphone")
        try await waitUntil("the test must finish") { pane.voiceMicrophoneTestTask == nil }
        XCTAssertEqual(pane.voiceMicrophoneRow.state, .finished(.heard))
        XCTAssertTrue(announced.contains(loc.s("prefs.voice.mic.result.heard")))

        press(pane.voiceMicrophoneRow.testButton)
        XCTAssertEqual(pane.voiceMicrophoneRow.state, .testing)

        press(pane.voiceMicrophoneRow.soundSettingsButton)
        XCTAssertEqual(world.openedSoundSettings, 1)
    }

    func testVoiceOverSaysWhenToSpeakBeforeTheMicrophoneOpens() async throws {
        let world = World()
        world.isVoiceOverRunning = true
        var isSpeaking = true
        world.speech = {
            while isSpeaking, !Task.isCancelled { try? await Task.sleep(nanoseconds: 2_000_000) }
        }
        let opened = OpenCount()
        let pane = makePane(world) { _ in
            await opened.add()
            return .heard
        }
        defer { pane.retireLiveOperations() }
        let row = pane.voiceMicrophoneRow
        XCTAssertEqual(row.testButton.accessibilityHelp(), loc.s("prefs.voice.mic.test.help"))

        press(row.testButton)
        try await waitUntil("the instruction must be spoken") { !world.spokenBeforeTest.isEmpty }
        XCTAssertEqual(world.spokenBeforeTest, [loc.s("prefs.voice.mic.speakNow")])
        XCTAssertEqual(row.state, .testing, "Stop must work during the wait")
        var count = await opened.value
        XCTAssertEqual(count, 0, "The microphone must stay closed while VoiceOver speaks")

        isSpeaking = false
        try await waitUntil("the test must finish") { pane.voiceMicrophoneTestTask == nil }
        XCTAssertEqual(row.state, .finished(.heard))
        count = await opened.value
        XCTAssertEqual(count, 1)

        // Stop during the instruction: the microphone never opens.
        isSpeaking = true
        press(row.testButton)
        try await waitUntil("the instruction must be spoken again") { world.spokenBeforeTest.count == 2 }
        press(row.testButton)
        try await waitUntil("the test must stop") { pane.voiceMicrophoneTestTask == nil }
        XCTAssertEqual(row.state, .finished(.stopped))
        count = await opened.value
        XCTAssertEqual(count, 1)
    }

    private actor OpenCount {
        private(set) var value = 0
        func add() { value += 1 }
    }

    func testDictationAndClosingBothEndAMicrophoneTest() async {
        let world = World()
        let ended = expectation(description: "both tests cancelled")
        ended.expectedFulfillmentCount = 2
        let pane = makePane(world) { _ in
            while !Task.isCancelled { try? await Task.sleep(nanoseconds: 2_000_000) }
            ended.fulfill()
            return .stopped
        }

        press(pane.voiceMicrophoneRow.testButton)
        NotificationCenter.default.post(name: .devTypeVoiceLiveDictationWillStart, object: nil)
        XCTAssertNil(pane.voiceMicrophoneTestTask)
        XCTAssertEqual(pane.voiceMicrophoneRow.state, .idle)

        press(pane.voiceMicrophoneRow.testButton)
        pane.retireLiveOperations()
        XCTAssertEqual(pane.voiceMicrophoneRow.state, .idle)
        await fulfillment(of: [ended], timeout: 5)
    }

    func testMicrophoneTestRefusesDuringDictation() {
        let world = World()
        world.isDictating = true
        let pane = makePane(world) { _ in
            XCTFail("the microphone must not be opened")
            return .heard
        }
        defer { pane.retireLiveOperations() }
        press(pane.voiceMicrophoneRow.testButton)
        XCTAssertEqual(pane.voiceMicrophoneRow.state, .finished(.busy))
    }

    // MARK: Gemini key

    func testSavingNeedsADraft() throws {
        let pane = makePane(World())
        defer { pane.retireLiveOperations() }
        let save = try XCTUnwrap(pane.geminiKeySaveButton)
        XCTAssertFalse(save.isEnabled)
        enterDraft("  ", in: pane)
        XCTAssertFalse(save.isEnabled)
        enterDraft("draft", in: pane)
        XCTAssertTrue(save.isEnabled)
    }

    func testInconclusiveCheckSavesOnlyWhenTheUserSaysSo() async throws {
        let world = World()
        let pane = makePane(world, validation: .rateLimited)
        defer { pane.retireLiveOperations() }
        let save = try XCTUnwrap(pane.geminiKeySaveButton)
        let saveAnyway = try XCTUnwrap(pane.geminiKeySaveAnywayButton)
        XCTAssertTrue(saveAnyway.isHidden)

        enterDraft(" draft ", in: pane)
        press(save)
        try await waitUntil("the check must finish") { !pane.geminiKeyValidationLifecycle.isActive }
        XCTAssertNil(world.storedKey, "An inconclusive check must never save by itself")
        XCTAssertFalse(saveAnyway.isHidden)
        XCTAssertEqual(pane.geminiAPIKeyField.stringValue, " draft ")

        // Switching to the browser and back reloads the pane; the offer has to survive that.
        pane.reload()
        XCTAssertFalse(saveAnyway.isHidden)

        press(saveAnyway)
        XCTAssertEqual(world.storedKey, "draft")
        XCTAssertTrue(saveAnyway.isHidden)
        XCTAssertTrue(pane.geminiAPIKeyField.stringValue.isEmpty)
        XCTAssertFalse(save.isEnabled)
    }

    func testEditingOrDeletingWithdrawsTheOffer() async throws {
        let world = World()
        let pane = makePane(world, validation: .networkError(reason: "offline"))
        defer { pane.retireLiveOperations() }
        let save = try XCTUnwrap(pane.geminiKeySaveButton)
        let saveAnyway = try XCTUnwrap(pane.geminiKeySaveAnywayButton)

        enterDraft("draft", in: pane)
        press(save)
        try await waitUntil("offer") { !saveAnyway.isHidden }
        enterDraft("another", in: pane)
        XCTAssertTrue(saveAnyway.isHidden)
        XCTAssertNil(pane.geminiUnverifiedKeyOffer)

        press(save)
        try await waitUntil("offer") { !saveAnyway.isHidden }
        // Even without an edit notification, a different draft is not the one that was checked.
        pane.geminiAPIKeyField.stringValue = "swapped"
        press(saveAnyway)
        XCTAssertNil(world.storedKey)
        XCTAssertTrue(saveAnyway.isHidden)

        enterDraft("draft", in: pane)
        press(save)
        try await waitUntil("offer") { !saveAnyway.isHidden }
        press(try XCTUnwrap(pane.geminiKeyDeleteButton))
        XCTAssertTrue(saveAnyway.isHidden)
        XCTAssertNil(world.storedKey)
    }

    func testRejectedKeyIsNeverOffered() async throws {
        let world = World()
        let pane = makePane(world, validation: .invalidKey(reason: "bad"))
        defer { pane.retireLiveOperations() }
        enterDraft("draft", in: pane)
        press(try XCTUnwrap(pane.geminiKeySaveButton))
        try await waitUntil("the check must finish") { !pane.geminiKeyValidationLifecycle.isActive }
        XCTAssertNil(world.storedKey)
        XCTAssertNil(pane.geminiUnverifiedKeyOffer)
        XCTAssertEqual(pane.geminiKeySaveAnywayButton?.isHidden, true)
    }

    func testUnverifiedOfferCoversOnlyTheCheckedDraft() {
        let offer = GeminiUnverifiedKeyOffer(draft: "secret-draft")
        XCTAssertTrue(offer.covers("secret-draft"))
        XCTAssertFalse(offer.covers("secret-draft2"))
        XCTAssertFalse(offer.covers(""))
        XCTAssertFalse(String(describing: offer).contains("secret-draft"), "The offer must not carry the key")
        XCTAssertFalse(GeminiUnverifiedKeyOffer(draft: "").covers(""))
    }
}
