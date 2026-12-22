#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Test support, never linked into the app. Every test target depends on this target, so loading
/// a test bundle installs the shield before any test runs: each `NSWindow` the test process
/// creates stays fully transparent at the WindowServer, while `alphaValue` keeps reporting what
/// the code under test set. `isVisible`, frame, level and key status are untouched, so
/// layout, ordering and fade assertions behave as they would on screen. Nothing reaches the
/// person at the keyboard. It governs what is drawn, not focus or activation. See
/// TestWindowShield.m for how AppKit's own alpha reads are handled.
///
/// Set `DEVTYPE_TEST_SHOW_WINDOWS=1` to see test windows while debugging one.
///
/// The same load-time hook also gives each test process a private `UserDefaults.standard`, so
/// tests no longer share (and leave behind) values in the machine-wide xctest preferences domain.
/// Set `DEVTYPE_TEST_SHARED_DEFAULTS=1` to use the shared domain while debugging one.
///
/// Returns whether the shield is active in this process.
BOOL DTTestWindowShieldIsInstalled(void);

/// The temporary directory private to this test process, or nil when it is not installed.
///
/// `FileManager.default.temporaryDirectory` returns it, so everything a test or a default store
/// writes there is removed when the process exits. A process that crashed or was killed leaves its
/// directory behind; the next test process removes it, and never one whose process still runs.
/// Set `DEVTYPE_TEST_SHARED_TMP=1` to keep the files while debugging. See TestScratchDirectory.m.
NSString *_Nullable DTTestScratchDirectory(void);

/// Removes the directories in `parent` that such a process left and that no live process owns.
/// Runs by itself when a test process starts; exposed so its rules can be tested.
void DTRemoveStaleTestScratch(NSString *parent);

NS_ASSUME_NONNULL_END
