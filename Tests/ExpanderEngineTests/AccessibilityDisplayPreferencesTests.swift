import XCTest
@testable import ExpanderEngine

final class AccessibilityDisplayPreferencesTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!
    private var originalDefaults: UserDefaults!

    override func setUpWithError() throws {
        try super.setUpWithError()
        suiteName = "devtype-accessibility-prefs-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        originalDefaults = AccessibilityDisplayPreferences.defaults
        AccessibilityDisplayPreferences.defaults = defaults
    }

    override func tearDown() {
        AccessibilityDisplayPreferences.defaults = originalDefaults
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testUnsetPreferencesFollowTheSystemAndKeepEverythingSpoken() {
        XCTAssertNil(AccessibilityDisplayPreferences.textScale)
        XCTAssertFalse(AccessibilityDisplayPreferences.increaseContrast)
        XCTAssertFalse(AccessibilityDisplayPreferences.reduceMotion)
        XCTAssertFalse(AccessibilityDisplayPreferences.reduceTransparency)
        XCTAssertFalse(AccessibilityDisplayPreferences.differentiateWithoutColor)
        XCTAssertEqual(AccessibilityDisplayPreferences.messageDuration, .standard)
        XCTAssertEqual(AccessibilityDisplayPreferences.messageSpeech, .all)
        XCTAssertTrue(AccessibilityDisplayPreferences.speaksShortcutHints)
    }

    func testTextScaleAcceptsOnlyTheSupportedSizes() {
        for scale in AccessibilityDisplayPreferences.allowedTextScales {
            AccessibilityDisplayPreferences.textScale = scale
            XCTAssertEqual(AccessibilityDisplayPreferences.textScale, scale)
        }
        for rejected in [0.5, 1.3, 2.0, -1, .nan, .infinity] {
            AccessibilityDisplayPreferences.textScale = 1.25
            AccessibilityDisplayPreferences.textScale = rejected
            XCTAssertNil(AccessibilityDisplayPreferences.textScale, "\(rejected) must fall back to macOS")
        }
        // Written by hand, not through the setter.
        defaults.set(7.0, forKey: AccessibilityDisplayPreferences.textScaleKey)
        XCTAssertNil(AccessibilityDisplayPreferences.textScale)
        defaults.set("large", forKey: AccessibilityDisplayPreferences.textScaleKey)
        XCTAssertNil(AccessibilityDisplayPreferences.textScale)
        defaults.set(Float(1.1), forKey: AccessibilityDisplayPreferences.textScaleKey)
        XCTAssertEqual(AccessibilityDisplayPreferences.textScale, 1.1)
    }

    func testUnknownStoredChoicesFallBackToTheDefaults() {
        defaults.set("forever", forKey: AccessibilityDisplayPreferences.messageDurationKey)
        defaults.set("off", forKey: AccessibilityDisplayPreferences.messageSpeechKey)
        XCTAssertEqual(AccessibilityDisplayPreferences.messageDuration, .standard)
        XCTAssertEqual(AccessibilityDisplayPreferences.messageSpeech, .all)
    }

    func testMessageDurationMultipliers() {
        XCTAssertEqual(MessageDurationPreference.allCases.map(\.multiplier), [1, 2, 4])
    }

    func testOnlyDisplayChangesAnnounceADisplayChange() {
        var posts = 0
        let token = NotificationCenter.default.addObserver(
            forName: AccessibilityDisplayPreferences.displayDidChangeNotification,
            object: nil,
            queue: nil
        ) { _ in posts += 1 }
        defer { NotificationCenter.default.removeObserver(token) }

        AccessibilityDisplayPreferences.textScale = 1.5
        AccessibilityDisplayPreferences.increaseContrast = true
        AccessibilityDisplayPreferences.reduceMotion = true
        AccessibilityDisplayPreferences.reduceTransparency = true
        AccessibilityDisplayPreferences.differentiateWithoutColor = true
        XCTAssertEqual(posts, 5)

        AccessibilityDisplayPreferences.messageDuration = .longest
        AccessibilityDisplayPreferences.messageSpeech = .warningsAndErrors
        AccessibilityDisplayPreferences.speaksShortcutHints = false
        XCTAssertEqual(posts, 5, "speech and timing must not reflow every open window")
    }

    // MARK: - Typing timing

    func testUndoWindowIsClampedStoredAndResettable() {
        XCTAssertEqual(InjectTiming.undoWindow(defaults: defaults), InjectTiming.undoExpansionWindow)
        InjectTiming.setUndoWindow(3.5, defaults: defaults)
        XCTAssertEqual(InjectTiming.undoWindow(defaults: defaults), 3.5)
        InjectTiming.setUndoWindow(60, defaults: defaults)
        XCTAssertEqual(InjectTiming.undoWindow(defaults: defaults), InjectTiming.undoWindowCeiling)
        InjectTiming.setUndoWindow(nil, defaults: defaults)
        XCTAssertNil(defaults.object(forKey: InjectTiming.undoWindowDefaultsKey))
        XCTAssertEqual(InjectTiming.undoWindow(defaults: defaults), InjectTiming.undoExpansionWindow)
    }

    func testShorterTriggerWaitAppliesWithoutARelaunchAndKeepsItsMillisecondFormat() {
        defer { EventTapEngine.reloadPrefixDebounceInterval() }

        EventTapEngine.setPrefixDebounceInterval(0.8, defaults: defaults)
        XCTAssertEqual(defaults.integer(forKey: EventTapEngine.prefixDebounceMsDefaultsKey), 800)
        XCTAssertEqual(EventTapEngine.prefixDebounceInterval, 0.8, accuracy: 0.0_001)

        EventTapEngine.setPrefixDebounceInterval(9, defaults: defaults)
        XCTAssertEqual(EventTapEngine.prefixDebounceInterval, EventTapEngine.prefixDebounceCeiling)

        EventTapEngine.setPrefixDebounceInterval(nil, defaults: defaults)
        XCTAssertNil(defaults.object(forKey: EventTapEngine.prefixDebounceMsDefaultsKey))
        XCTAssertEqual(EventTapEngine.prefixDebounceInterval, EventTapEngine.defaultPrefixDebounceInterval)
    }

    func testShorterTriggerWaitClamp() {
        XCTAssertEqual(EventTapEngine.clampedPrefixDebounceInterval(milliseconds: 0), 0.5)
        XCTAssertEqual(EventTapEngine.clampedPrefixDebounceInterval(milliseconds: -5), 0.5)
        XCTAssertEqual(EventTapEngine.clampedPrefixDebounceInterval(milliseconds: 10), 0.1)
        XCTAssertEqual(EventTapEngine.clampedPrefixDebounceInterval(milliseconds: 650), 0.65)
        XCTAssertEqual(EventTapEngine.clampedPrefixDebounceInterval(milliseconds: 60_000), 2.0)
        XCTAssertGreaterThan(
            EventTapEngine.heldExpansionStaleTimeout,
            EventTapEngine.prefixDebounceCeiling * 4,
            "Even the longest wait a user can choose must not race expiry."
        )
    }
}
