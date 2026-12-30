import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import Foundation

/// Pure policy governing when `EventTapEngine` refreshes `FrontmostContext.browserURL`
/// and which `BrowserURLBridge.ResolutionMode` it uses.
public struct BrowserURLResolutionPolicy: Equatable, Sendable {
    public enum Decision: Equatable, Sendable {
        case skip
        case resolve(BrowserURLBridge.ResolutionMode)
    }

    public init() {}

    /// Resolves whether the active browser tab URL should be refreshed for `bundleID`.
    ///
    /// - Returns `.skip` when Secure Event Input is active, or `bundleID` is not a supported
    ///   browser / installed web app, or the app is muted without any URL app rule requiring check.
    /// - Returns `.resolve(.snippetScoped)` when `hasURLAppRules` is true or
    ///   `snapshot.requiresBrowserURLResolution(for:)` is true.
    /// - Returns `.resolve(.nonPromptingAI)` when AI is enabled with zero URL-scoped snippets and
    ///   no URL app rules, so web apps populate `FrontmostContext.browserURL` without prompting.
    public func decision(
        bundleID: String?,
        snapshot: SnippetMatchSnapshot,
        isAIEnabled: Bool,
        isMuted: Bool = false,
        isSecureInputActive: Bool = false,
        hasURLAppRules: Bool = false
    ) -> Decision {
        guard !isSecureInputActive else { return .skip }
        guard let bundleID,
              BrowserURLBridge.resolutionStrategy(for: bundleID) != .unsupported else {
            return .skip
        }
        if hasURLAppRules {
            return .resolve(.snippetScoped)
        }
        guard !isMuted else { return .skip }
        if snapshot.requiresBrowserURLResolution(for: bundleID) {
            return .resolve(.snippetScoped)
        }
        if isAIEnabled {
            return .resolve(.nonPromptingAI)
        }
        return .skip
    }
}

/// Cached frontmost context maintenance and observers.
extension EventTapEngine {
    // MARK: - §2.3 cached-context maintenance

    /// Reads `NSWorkspace` **on main** and refreshes the cached frontmost context.
    /// Public so the app can re-prime after a state change it knows about.
    public func primeFrontmostContext() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.primeFrontmostContext()
            }
            return
        }
        let app = NSWorkspace.shared.frontmostApplication
        updateFrontmostContext(
            bundleID: app?.bundleIdentifier,
            processID: app?.processIdentifier,
            executablePath: app?.executableURL?.path,
            appName: app?.localizedName
        )
        // Enable Chromium/Electron manual accessibility for the already-frontmost app at startup
        // so the very first expansion does not wait for an app switch.
        if let pid = app?.processIdentifier,
           pid > 0,
           pid != ProcessInfo.processInfo.processIdentifier {
            DispatchQueue.main.async {
                AXContextChecker.shared.ensureManualAccessibility(pid: pid)
            }
        }
    }

    func updateFrontmostContext(
        bundleID: String?,
        processID: pid_t?,
        executablePath: String? = nil,
        appName: String? = nil
    ) {
        let terminal = bundleID.map { AXContextChecker.shared.isTerminalBundleID($0) } ?? false
        let canonical = bundleID.map { AXWriteCapabilityStore.canonicalBundleID($0) }
        contextLock.lock()
        let previousMuted = _frontmostContext.isMuted
        let previousPID = _frontmostContext.processID
        let sameApp = _frontmostContext.bundleID == bundleID && _frontmostContext.processID == processID
        let retainedTitle = sameApp ? _frontmostContext.windowTitle : nil
        let retainedURL = sameApp ? _frontmostContext.browserURL : nil
        let resolvedExecutablePath = executablePath ?? (sameApp ? _frontmostContext.executablePath : nil)
        let resolvedAppName = appName ?? (sameApp ? _frontmostContext.appName : nil)
        contextLock.unlock()

        // Pure lookups behind `AppRuleStore`'s lock — no AppKit, so the tap thread never repeats them.
        let muted = bundleID.map {
            AppRuleStore.shared.isBlocked($0, windowTitle: retainedTitle, browserURL: retainedURL)
        } ?? false
        let expansionPolicyOverride = AppRuleStore.shared.expansionPolicy(
            for: bundleID,
            windowTitle: retainedTitle,
            browserURL: retainedURL
        )
        let hasPendingURLAppRules = AppRuleStore.shared.hasURLContextRules(for: bundleID)

        contextLock.lock()
        let updated = FrontmostContext(
            bundleID: bundleID,
            appName: resolvedAppName,
            canonicalBundleID: canonical,
            processID: processID,
            executablePath: resolvedExecutablePath,
            windowTitle: retainedTitle,
            browserURL: retainedURL,
            isMuted: muted,
            isTerminal: terminal,
            expansionPolicyOverride: expansionPolicyOverride,
            hasPendingURLAppRules: hasPendingURLAppRules
        )
        _frontmostContext = updated
        contextLock.unlock()
        if muted != previousMuted {
            notifyMutedContextChanged(muted)
            if muted {
                clearProactiveContextBuffer(reason: .muted)
            }
        }
        if !sameApp {
            clearProactiveContextBuffer(reason: .focusChanged)
            if let previousPID, previousPID > 0 {
                browserURLBridge.invalidate(processID: previousPID)
            }
            if let processID, processID > 0, processID != previousPID {
                browserURLBridge.invalidate(processID: processID)
            }
            if !isDevTypeFrontmost() {
                resumeFromAppSwitchIfNeeded(newBundleID: bundleID, newPID: processID)
            }
        }

        installAXWindowObserver(for: processID)
        scheduleBrowserURLRefreshIfNeeded(for: updated, snapshot: matchSnapshot)
        if !sameApp {
            dispatchFocusPrewarmOffMain(isMuted: muted)
        }
    }

    /// Test seam for seeding cached frontmost context without live `NSWorkspace` / `AXObserver`.
    /// Detaches both, so an app activated on the desktop mid-test cannot replace the seed.
    func setFrontmostContextForTesting(_ context: FrontmostContext) {
        removeAppSwitchObserver()
        removeAXWindowObserver()
        contextLock.lock()
        _frontmostContext = context
        contextLock.unlock()
    }

    // MARK: - AXObserver window-title cache + conditional browser URL refresh

    /// Updates cached `windowTitle` for `pid`, checks the in-memory `(processID, windowTitle)`
    /// browser URL cache, and triggers an asynchronous Apple Events refresh only when the active
    /// snippet snapshot has an enabled URL-scoped rule for the frontmost browser.
    func handleWindowTitleUpdate(pid: pid_t, title: String?) {
        let normalizedTitle: String?
        if let title {
            normalizedTitle = title.isEmpty ? nil : title
        } else {
            normalizedTitle = nil
        }

        contextLock.lock()
        guard _frontmostContext.processID == pid else {
            contextLock.unlock()
            return
        }
        let titleChanged = _frontmostContext.windowTitle != normalizedTitle
        _frontmostContext.windowTitle = normalizedTitle
        let key = _frontmostContext.urlCacheKey
        contextLock.unlock()

        if titleChanged {
            browserURLBridge.invalidate(processID: pid)
        }

        let cachedURL = browserURLBridge.cachedURL(for: key)

        contextLock.lock()
        guard _frontmostContext.processID == pid, _frontmostContext.windowTitle == normalizedTitle else {
            contextLock.unlock()
            return
        }
        let bundleID = _frontmostContext.bundleID
        let effectiveURL: String?
        if let cachedURL {
            _frontmostContext.browserURL = cachedURL
            effectiveURL = cachedURL
        } else if titleChanged {
            _frontmostContext.browserURL = nil
            effectiveURL = nil
        } else {
            effectiveURL = _frontmostContext.browserURL
        }
        contextLock.unlock()

        let muted = bundleID.map {
            AppRuleStore.shared.isBlocked($0, windowTitle: normalizedTitle, browserURL: effectiveURL)
        } ?? false
        let policyOverride = AppRuleStore.shared.expansionPolicy(
            for: bundleID,
            windowTitle: normalizedTitle,
            browserURL: effectiveURL
        )
        let compiledDelimiterSet = policyOverride.map { CompiledDelimiterSet($0.delimiterSet) }
        let hasPendingURLAppRules = AppRuleStore.shared.hasURLContextRules(for: bundleID)

        var muteChanged = false
        contextLock.lock()
        guard _frontmostContext.processID == pid, _frontmostContext.windowTitle == normalizedTitle else {
            contextLock.unlock()
            return
        }
        let previousMuted = _frontmostContext.isMuted
        _frontmostContext.isMuted = muted
        _frontmostContext.expansionPolicyOverride = policyOverride
        _frontmostContext.compiledDelimiterSet = compiledDelimiterSet
        _frontmostContext.hasPendingURLAppRules = hasPendingURLAppRules
        muteChanged = muted != previousMuted
        let updated = _frontmostContext
        contextLock.unlock()

        if muteChanged {
            notifyMutedContextChanged(muted)
            if muted {
                clearProactiveContextBuffer(reason: .muted)
            }
        }

        if updated.browserURL == nil {
            scheduleBrowserURLRefreshIfNeeded(for: updated, snapshot: matchSnapshot)
        }
    }

    /// Refreshes the active browser tab URL asynchronously on `BrowserURLBridge`'s background queue
    /// according to `browserURLResolutionPolicy`: either when `AppRuleStore` has an active URL
    /// context rule or `snapshot` has an enabled URL-scoped snippet for `context.bundleID`
    /// (`.snippetScoped`), or when AI is enabled and requires web-app context (`.nonPromptingAI`,
    /// which never triggers an unsolicited Automation prompt).
    func scheduleBrowserURLRefreshIfNeeded(
        for context: FrontmostContext,
        snapshot: SnippetMatchSnapshot,
        ruleStore: AppRuleStore = .shared
    ) {
        guard let key = context.urlCacheKey,
              let bundleID = context.bundleID
        else {
            return
        }

        let hasURLAppRules = ruleStore.requiresBrowserURLResolution(
            for: bundleID,
            currentlyMuted: context.isMuted
        )
        let decision = browserURLResolutionPolicy.decision(
            bundleID: bundleID,
            snapshot: snapshot,
            isAIEnabled: isAIContextEnabledProvider(),
            isMuted: context.isMuted,
            isSecureInputActive: isSecureInputActiveProvider(),
            hasURLAppRules: hasURLAppRules
        )
        guard case .resolve(let mode) = decision,
              browserURLBridge.canResolveURL(for: bundleID, mode: mode)
        else {
            return
        }

        if let cached = browserURLBridge.cachedURL(for: key) {
            applyResolvedBrowserURL(cached, forKey: key, bundleID: bundleID, ruleStore: ruleStore)
            return
        }

        browserURLBridge.refreshAsync(key: key, bundleID: bundleID, mode: mode) { [weak self] result in
            guard let self else { return }
            self.applyResolvedBrowserURL(
                result.resolvedURL,
                forKey: key,
                bundleID: bundleID,
                ruleStore: ruleStore
            )
        }
    }

    private func applyResolvedBrowserURL(
        _ resolvedURL: String?,
        forKey key: FrontmostContext.URLCacheKey,
        bundleID: String,
        ruleStore: AppRuleStore
    ) {
        contextLock.lock()
        guard _frontmostContext.urlCacheKey == key else {
            contextLock.unlock()
            return
        }
        let windowTitle = _frontmostContext.windowTitle
        contextLock.unlock()

        let muted = ruleStore.isBlocked(bundleID, windowTitle: windowTitle, browserURL: resolvedURL)
        let policyOverride = ruleStore.expansionPolicy(
            for: bundleID,
            windowTitle: windowTitle,
            browserURL: resolvedURL
        )
        let compiledDelimiterSet = policyOverride.map { CompiledDelimiterSet($0.delimiterSet) }
        let hasPendingURLAppRules = ruleStore.hasURLContextRules(for: bundleID)

        var muteChanged = false
        contextLock.lock()
        if _frontmostContext.urlCacheKey == key {
            let previousMuted = _frontmostContext.isMuted
            _frontmostContext.browserURL = resolvedURL
            _frontmostContext.isMuted = muted
            _frontmostContext.expansionPolicyOverride = policyOverride
            _frontmostContext.compiledDelimiterSet = compiledDelimiterSet
            _frontmostContext.hasPendingURLAppRules = hasPendingURLAppRules
            muteChanged = muted != previousMuted
        }
        contextLock.unlock()

        if muteChanged {
            notifyMutedContextChanged(muted)
            if muted {
                clearProactiveContextBuffer(reason: .muted)
            }
        }
    }

    private static let axWindowObserverCallback: AXObserverCallback = { _, element, notification, refcon in
        guard let refcon else { return }
        let engine = Unmanaged<EventTapEngine>.fromOpaque(refcon).takeUnretainedValue()
        let name = notification as String
        engine.handleAXWindowNotification(element: element, notification: name)
    }

    func handleFocusedElementChange(pid: pid_t) {
        guard pid > 0 else { return }
        browserURLBridge.invalidate(processID: pid)
        contextLock.lock()
        guard _frontmostContext.processID == pid else {
            contextLock.unlock()
            return
        }
        _frontmostContext.browserURL = nil
        let updated = _frontmostContext
        contextLock.unlock()
        scheduleBrowserURLRefreshIfNeeded(for: updated, snapshot: matchSnapshot)
        dispatchFocusPrewarmOffMain(isMuted: updated.isMuted)
    }

    func dispatchFocusPrewarmOffMain(isMuted: Bool) {
        let isSecure = lock.withLock { _isSecureInputActive } || liveSecureInputProbe()
        guard claimProactivePrewarmSlotIfEligible(isSecureInput: isSecure, isMuted: isMuted) else {
            return
        }
        let prewarmHandler = proactivePrewarmHandler
        Task.detached(priority: .utility) {
            await prewarmHandler("focusChange")
        }
    }

    private func handleAXWindowNotification(element: AXUIElement, notification: String) {
        guard let pid = axObservedPID else { return }
        if notification == kAXFocusedWindowChangedNotification as String
            || notification == kAXMainWindowChangedNotification as String {
            browserURLBridge.invalidate(processID: pid)
            attachTitleNotificationToFocusedWindow(pid: pid)
            return
        }
        if notification == kAXFocusedUIElementChangedNotification as String {
            handleFocusedElementChange(pid: pid)
            return
        }
        if notification == kAXTitleChangedNotification as String {
            let title = Self.readAXTitle(of: element)
                ?? Self.readFocusedWindowTitle(pid: pid)
            handleWindowTitleUpdate(pid: pid, title: title)
        }
    }

    private func installAXWindowObserver(for pid: pid_t?) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.installAXWindowObserver(for: pid)
            }
            return
        }

        guard let pid, pid > 0, pid != ProcessInfo.processInfo.processIdentifier else {
            removeAXWindowObserverOnMain()
            return
        }

        if axObservedPID == pid, axWindowObserver != nil {
            attachTitleNotificationToFocusedWindow(pid: pid)
            return
        }

        removeAXWindowObserverOnMain()

        guard AXIsProcessTrusted() else { return }

        var observer: AXObserver?
        let createStatus = AXObserverCreate(pid, Self.axWindowObserverCallback, &observer)
        guard createStatus == .success, let observer else { return }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, AXContextChecker.messagingTimeoutSeconds)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        _ = AXObserverAddNotification(observer, appElement, kAXFocusedWindowChangedNotification as CFString, refcon)
        _ = AXObserverAddNotification(observer, appElement, kAXMainWindowChangedNotification as CFString, refcon)
        _ = AXObserverAddNotification(observer, appElement, kAXFocusedUIElementChangedNotification as CFString, refcon)

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        axWindowObserver = observer
        axObservedPID = pid
        attachTitleNotificationToFocusedWindow(pid: pid)
    }

    private func attachTitleNotificationToFocusedWindow(pid: pid_t) {
        guard let observer = axWindowObserver, axObservedPID == pid else { return }
        if let previousWindow = axObservedWindow {
            _ = AXObserverRemoveNotification(observer, previousWindow, kAXTitleChangedNotification as CFString)
            axObservedWindow = nil
        }

        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, AXContextChecker.messagingTimeoutSeconds)
        var focusedWindowRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            appElement,
            kAXFocusedWindowAttribute as CFString,
            &focusedWindowRef
        )
        guard status == .success,
              let focusedWindowRef,
              CFGetTypeID(focusedWindowRef) == AXUIElementGetTypeID()
        else {
            handleWindowTitleUpdate(pid: pid, title: nil)
            return
        }

        // swiftlint:disable:next force_cast
        let windowElement = focusedWindowRef as! AXUIElement
        AXUIElementSetMessagingTimeout(windowElement, AXContextChecker.messagingTimeoutSeconds)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        _ = AXObserverAddNotification(observer, windowElement, kAXTitleChangedNotification as CFString, refcon)
        axObservedWindow = windowElement

        let title = Self.readAXTitle(of: windowElement)
        handleWindowTitleUpdate(pid: pid, title: title)
    }

    private static func readAXTitle(of element: AXUIElement) -> String? {
        AXUIElementSetMessagingTimeout(element, AXContextChecker.messagingTimeoutSeconds)
        var value: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &value)
        guard status == .success else { return nil }
        return value as? String
    }

    private static func readFocusedWindowTitle(pid: pid_t) -> String? {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, AXContextChecker.messagingTimeoutSeconds)
        var focusedWindowRef: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(
            appElement,
            kAXFocusedWindowAttribute as CFString,
            &focusedWindowRef
        )
        guard status == .success,
              let focusedWindowRef,
              CFGetTypeID(focusedWindowRef) == AXUIElementGetTypeID()
        else {
            return nil
        }
        // swiftlint:disable:next force_cast
        let windowElement = focusedWindowRef as! AXUIElement
        return readAXTitle(of: windowElement)
    }

    /// The observer fields are main-only state. The one off-main caller is `deinit`, where nothing
    /// else holds the engine, so reading them is safe, but writing them for main's benefit is not
    /// needed and hopping to main with `self` is impossible. The run-loop source goes first and at
    /// once (`CFRunLoopRemoveSource` is thread-safe): the AX callback carries this engine as an
    /// unretained refcon, so no callback may be delivered once `deinit` returns. The window's
    /// title notification is then removed on main from captured values.
    func removeAXWindowObserver() {
        if Thread.isMainThread {
            removeAXWindowObserverOnMain()
            return
        }
        guard let observer = axWindowObserver else { return }
        let window = axObservedWindow
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        if let window {
            DispatchQueue.main.async {
                _ = AXObserverRemoveNotification(observer, window, kAXTitleChangedNotification as CFString)
            }
        }
    }

    private func removeAXWindowObserverOnMain() {
        if let observer = axWindowObserver {
            if let window = axObservedWindow {
                _ = AXObserverRemoveNotification(observer, window, kAXTitleChangedNotification as CFString)
            }
            CFRunLoopRemoveSource(
                CFRunLoopGetMain(),
                AXObserverGetRunLoopSource(observer),
                .commonModes
            )
        }
        axWindowObserver = nil
        axObservedPID = nil
        axObservedWindow = nil
    }

    /// §2.3: copies the owner's snapshot into the tap's own flag once per input-source change
    /// instead of once per keystroke. Never calls TIS; any thread.
    func refreshInputSourceCache() {
        let allow = KeyboardLayoutState.shared.snapshot().isTwoSetKorean
        contextLock.lock()
        _allowPhysicalFallback = allow
        contextLock.unlock()
    }

    func installMuteListObserver() {
        guard !muteObserverInstalled else { return }
        muteObserverInstalled = true
        AppRuleStore.shared.addListener { [weak self] in
            self?.refreshAppRuleContext()
        }
    }

    func refreshMuteFlag() {
        refreshAppRuleContext()
    }

    /// Re-evaluates cached `isMuted`, `expansionPolicyOverride`, and URL rule presence from
    /// `AppRuleStore` for the current frontmost context without touching AppKit.
    public func refreshAppRuleContext(from ruleStore: AppRuleStore = .shared) {
        contextLock.lock()
        let bundleID = _frontmostContext.bundleID
        let windowTitle = _frontmostContext.windowTitle
        let browserURL = _frontmostContext.browserURL
        contextLock.unlock()
        let muted = bundleID.map {
            ruleStore.isBlocked($0, windowTitle: windowTitle, browserURL: browserURL)
        } ?? false
        let policyOverride = ruleStore.expansionPolicy(
            for: bundleID,
            windowTitle: windowTitle,
            browserURL: browserURL
        )
        let compiledDelimiterSet = policyOverride.map { CompiledDelimiterSet($0.delimiterSet) }
        let hasPendingURLAppRules = ruleStore.hasURLContextRules(for: bundleID)
        var changed = false
        var updatedContext: FrontmostContext?
        contextLock.lock()
        // An app or window switch may have landed between the two sections — only apply if still current.
        if _frontmostContext.bundleID == bundleID,
           _frontmostContext.windowTitle == windowTitle,
           _frontmostContext.browserURL == browserURL {
            let previousMuted = _frontmostContext.isMuted
            _frontmostContext.isMuted = muted
            _frontmostContext.expansionPolicyOverride = policyOverride
            _frontmostContext.compiledDelimiterSet = compiledDelimiterSet
            _frontmostContext.hasPendingURLAppRules = hasPendingURLAppRules
            changed = muted != previousMuted
            updatedContext = _frontmostContext
        }
        contextLock.unlock()
        if changed {
            notifyMutedContextChanged(muted)
            if muted {
                clearProactiveContextBuffer(reason: .muted)
            }
        }
        if let updatedContext, updatedContext.browserURL == nil, hasPendingURLAppRules {
            scheduleBrowserURLRefreshIfNeeded(for: updatedContext, snapshot: matchSnapshot, ruleStore: ruleStore)
        }
    }

    func installAppSwitchObserver() {
        LastExternalAppTracker.shared.start()
        guard appSwitchObserver == nil else { return }
        appSwitchObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard let self else { return }
            pipeline.clearLastExpansion()
            // §2.3: refresh the cache here rather than calling NSWorkspace from the tap thread.
            // The notification already carries the application that just activated.
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self.updateFrontmostContext(
                    bundleID: app.bundleIdentifier,
                    processID: app.processIdentifier,
                    executablePath: app.executableURL?.path,
                    appName: app.localizedName
                )
                // Ask a Chromium app to publish its accessibility tree now, on the switch,
                // rather than while a trigger is mid-expansion. Without the tree there is no
                // focused element, so the erase precondition cannot verify the field and every
                // expand in the app degrades to best-effort. `SelectionMonitor` does the same
                // poke, but only while the AI feature is on — expansion must not depend on that.
                // Memoized per pid. A cold app often times out the first 50 ms write; one follow-up
                // then settles "unsupported" or turns the Chromium tree on. Dispatched off this
                // notification thread so the tap never waits on AX IPC.
                let pid = app.processIdentifier
                if pid > 0, pid != ProcessInfo.processInfo.processIdentifier {
                    DispatchQueue.main.async {
                        AXContextChecker.shared.ensureManualAccessibility(pid: pid)
                    }
                }
            } else {
                self.primeFrontmostContext()
            }
            self.resetBuffer()
        }
    }

    func removeAppSwitchObserver() {
        if let observer = appSwitchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            appSwitchObserver = nil
        }
    }

    /// The layout owner refreshes on main (initial prime and every system layout change) and
    /// calls back here on main.
    func installInputSourceObserver() {
        guard layoutListener == nil else { return }
        layoutListener = KeyboardLayoutState.shared.addChangeListener { [weak self] in
            // §2.3: recompute the physical-fallback flag here, not per keystroke.
            self?.refreshInputSourceCache()
            self?.resetBuffer()
        }
    }

    func removeInputSourceObserver() {
        if let token = layoutListener {
            KeyboardLayoutState.shared.removeChangeListener(token)
            layoutListener = nil
        }
    }
}
