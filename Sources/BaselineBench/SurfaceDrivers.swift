import AppKit
import ApplicationServices
import BaselineBenchCore
import Carbon.HIToolbox
import CoreGraphics
import DevTypeSafety
import Foundation
import SafariHarnessCore

struct TrialMeasurement {
    let delivered: Bool
    let latencyMs: Double
}

protocol SurfaceDriver {
    var surfaceID: BenchmarkSurfaceID { get }
    func prepare() throws
    func clearField() throws
    func readField() -> String
    func cleanup()
}

final class BenchmarkHIDPoster {
    private let source: CGEventSource?

    init() {
        source = CGEventSource(stateID: .hidSystemState)
        source?.userData = 0
    }

    func type(_ text: String, pace: Pace, rng: inout JitterRNG) throws {
        for character in text {
            for event in try KeyPlan.events(for: character) {
                guard let cg = CGEvent(
                    keyboardEventSource: source,
                    virtualKey: event.keyCode,
                    keyDown: event.down
                ) else { continue }
                let isModifier = Modifier.allCases.contains { $0.keyCode == event.keyCode }
                if !isModifier {
                    cg.flags = CGEventFlags(rawValue: event.flags.rawValue)
                }
                cg.post(tap: .cghidEventTap)
                if event.down, !isModifier {
                    Thread.sleep(forTimeInterval: Double(pace.sampleHold(&rng)) / 1_000.0)
                }
            }
            Thread.sleep(forTimeInterval: Double(pace.sampleGap(&rng)) / 1_000.0)
        }
    }

    func pressSpace() {
        for down in [true, false] {
            if let cg = CGEvent(keyboardEventSource: source, virtualKey: KeyPlan.spaceKey, keyDown: down) {
                cg.post(tap: .cghidEventTap)
            }
            Thread.sleep(forTimeInterval: 0.012)
        }
    }
}

/// Ephemeral native AppKit `NSWindow` + `NSTextView` surface driver.
final class AppKitSurfaceDriver: SurfaceDriver {
    let surfaceID: BenchmarkSurfaceID = .appkit
    private var window: NSWindow?
    private var textView: NSTextView?

    func prepare() throws {
        DispatchQueue.main.sync {
            let app = NSApplication.shared
            app.setActivationPolicy(.regular)
            let rect = NSRect(x: 120, y: 120, width: 520, height: 220)
            let win = NSWindow(
                contentRect: rect,
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            win.title = "DevType BaselineBench AppKit Surface"
            let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 220))
            tv.isAutomaticTextReplacementEnabled = true
            tv.isAutomaticSpellingCorrectionEnabled = false
            tv.isAutomaticQuoteSubstitutionEnabled = false
            win.contentView = tv
            orderFrontCatchingException(win)
            win.makeFirstResponder(tv)
            app.activate(ignoringOtherApps: true)
            self.window = win
            self.textView = tv
        }
        Thread.sleep(forTimeInterval: 0.2)
    }

    func clearField() throws {
        DispatchQueue.main.sync {
            self.textView?.string = ""
            orderFrontCatchingException(self.window)
            if let tv = self.textView {
                self.window?.makeFirstResponder(tv)
            }
        }
        Thread.sleep(forTimeInterval: 0.05)
    }

    func readField() -> String {
        DispatchQueue.main.sync {
            self.textView?.string ?? ""
        }
    }

    func cleanup() {
        DispatchQueue.main.sync {
            self.window?.orderOut(nil)
            self.window = nil
            self.textView = nil
        }
    }
}

/// Drives a browser surface (Safari WebKit or Chromium-class) using AppleScript focus + DOM read.
final class BrowserSurfaceDriver: SurfaceDriver {
    let surfaceID: BenchmarkSurfaceID
    private let appName: String
    private let domID: String

    init(surfaceID: BenchmarkSurfaceID, appName: String, domID: String) {
        self.surfaceID = surfaceID
        self.appName = appName
        self.domID = domID
    }

    private func runAppleScript(_ script: String) -> String {
        SystemProbe.runProcess("/usr/bin/osascript", ["-e", script]).stdout
    }

    func prepare() throws {
        _ = runAppleScript("tell application \"\(appName)\" to activate")
        Thread.sleep(forTimeInterval: 0.25)
    }

    func clearField() throws {
        let js = "(function(){var el=document.getElementById('\(domID)');if(el){el.focus();if('value' in el){el.value='';}else{el.textContent='';}}})()"
        if surfaceID == .safariWebKit {
            _ = runAppleScript("tell application \"Safari\" to do JavaScript \"\(js)\" in current tab of front window")
        } else {
            _ = runAppleScript("tell application \"\(appName)\" to execute front window's active tab javascript \"\(js)\"")
        }
        Thread.sleep(forTimeInterval: 0.05)
    }

    func readField() -> String {
        let js = "(function(){var el=document.getElementById('\(domID)');if(!el)return '';return ('value' in el)?el.value:(el.textContent||'');})()"
        if surfaceID == .safariWebKit {
            return runAppleScript("tell application \"Safari\" to do JavaScript \"\(js)\" in current tab of front window")
        }
        return runAppleScript("tell application \"\(appName)\" to execute front window's active tab javascript \"\(js)\"")
    }

    func cleanup() {}
}

/// Drives an isolated macOS `Terminal.app` window running a non-executing capture command
/// (`stty sane; clear; exec /bin/cat > /dev/null`) so multi-line snippets never execute as
/// shell commands and the temporary window is always closed on exit.
final class TerminalSurfaceDriver: SurfaceDriver {
    let surfaceID: BenchmarkSurfaceID = .terminal
    private let appName: String
    private var windowID: Int?
    private var baselineContents: String = ""

    init(appName: String = "Terminal") {
        self.appName = appName
    }

    private func runAppleScript(_ script: String) -> (status: Int32, stdout: String) {
        SystemProbe.runProcess("/usr/bin/osascript", ["-e", script])
    }

    func prepare() throws {
        let escapedApp = escapeAppleScriptString(appName)
        if appName == "Terminal" {
            let script = """
            tell application "Terminal"
                activate
                do script "stty sane; clear; exec /bin/cat > /dev/null"
                return (id of front window) as string
            end tell
            """
            let result = runAppleScript(script)
            guard result.status == 0, let parsedWindowID = Int(result.stdout) else {
                throw NSError(
                    domain: "BaselineBench.TerminalSurfaceDriver",
                    code: 1,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Failed to open isolated Terminal.app benchmark window"
                    ]
                )
            }
            windowID = parsedWindowID
        } else {
            let result = runAppleScript("tell application \"\(escapedApp)\" to activate")
            guard result.status == 0 else {
                throw NSError(
                    domain: "BaselineBench.TerminalSurfaceDriver",
                    code: 2,
                    userInfo: [
                        NSLocalizedDescriptionKey: "Failed to activate terminal application '\(appName)'"
                    ]
                )
            }
        }
        Thread.sleep(forTimeInterval: 0.35)
        baselineContents = readRawContents()
    }

    func clearField() throws {
        let escapedApp = escapeAppleScriptString(appName)
        if appName == "Terminal", let windowID {
            _ = runAppleScript("""
            tell application "Terminal"
                activate
                set frontmost of (first window whose id is \(windowID)) to true
            end tell
            """)
        } else {
            _ = runAppleScript("tell application \"\(escapedApp)\" to activate")
        }
        Thread.sleep(forTimeInterval: 0.05)
        // Clear current canonical tty input line (Ctrl+U) and Terminal scrollback (Cmd+K).
        postKeyChord(keyCode: CGKeyCode(kVK_ANSI_U), flags: .maskControl)
        Thread.sleep(forTimeInterval: 0.03)
        postKeyChord(keyCode: CGKeyCode(kVK_ANSI_K), flags: .maskCommand)
        Thread.sleep(forTimeInterval: 0.08)
        baselineContents = readRawContents()
    }

    func readField() -> String {
        let raw = readRawContents()
        if !baselineContents.isEmpty, raw.hasPrefix(baselineContents) {
            return String(raw.dropFirst(baselineContents.count))
        }
        return raw
    }

    func cleanup() {
        defer {
            windowID = nil
            baselineContents = ""
        }
        if appName == "Terminal", let windowID {
            _ = runAppleScript("""
            tell application "Terminal"
                close (every window whose id is \(windowID)) saving no
            end tell
            """)
        }
    }

    private func readRawContents() -> String {
        if appName == "Terminal", let windowID {
            let result = runAppleScript("""
            tell application "Terminal"
                return contents of selected tab of (first window whose id is \(windowID))
            end tell
            """)
            if result.status == 0 {
                return result.stdout
            }
        }
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Terminal").first
            ?? NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == appName }) {
            return readFocusedAXText(pid: app.processIdentifier) ?? ""
        }
        return ""
    }
}

/// Drives a real Electron / IDE editor (Visual Studio Code by default, overridable via
/// `DEVTYPE_BENCH_IDE_APP` and `DEVTYPE_BENCH_IDE_BUNDLE_ID`) using an isolated temporary
/// scratch file and Accessibility readback, cleaning up the scratch tab and directory on exit.
final class ElectronIDESurfaceDriver: SurfaceDriver {
    let surfaceID: BenchmarkSurfaceID = .ideElectron
    private let appName: String
    private let bundleID: String
    private var scratchDirectory: URL?
    private var scratchFileURL: URL?
    private var appPID: pid_t?

    init(
        appName: String = "Visual Studio Code",
        bundleID: String = "com.microsoft.VSCode"
    ) {
        self.appName = appName
        self.bundleID = bundleID
    }

    func prepare() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-bench-ide-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let scratchFile = tempDir.appendingPathComponent("scratch.txt")
        try Data().write(to: scratchFile, options: .atomic)
        scratchDirectory = tempDir
        scratchFileURL = scratchFile

        let openResult = SystemProbe.runProcess("/usr/bin/open", ["-a", appName, scratchFile.path])
        guard openResult.status == 0 else {
            cleanup()
            throw NSError(
                domain: "BaselineBench.ElectronIDESurfaceDriver",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: "Failed to open scratch file in IDE '\(appName)'"
                ]
            )
        }

        let deadline = Date(timeIntervalSinceNow: 5.0)
        var resolvedApp: NSRunningApplication?
        while Date() < deadline {
            if let app = findTargetApplication() {
                resolvedApp = app
                break
            }
            Thread.sleep(forTimeInterval: 0.1)
        }

        guard let targetApp = resolvedApp else {
            cleanup()
            throw NSError(
                domain: "BaselineBench.ElectronIDESurfaceDriver",
                code: 2,
                userInfo: [
                    NSLocalizedDescriptionKey: "Timed out waiting for IDE '\(appName)' (\(bundleID)) to launch"
                ]
            )
        }

        appPID = targetApp.processIdentifier
        targetApp.activate(options: [.activateIgnoringOtherApps])
        enableManualAccessibility(pid: targetApp.processIdentifier)
        Thread.sleep(forTimeInterval: 0.5)
    }

    func clearField() throws {
        if let pid = appPID, let app = NSRunningApplication(processIdentifier: pid) {
            app.activate(options: [.activateIgnoringOtherApps])
        } else {
            let escaped = escapeAppleScriptString(appName)
            _ = SystemProbe.runProcess("/usr/bin/osascript", ["-e", "tell application \"\(escaped)\" to activate"])
        }
        Thread.sleep(forTimeInterval: 0.05)
        postKeyChord(keyCode: CGKeyCode(kVK_ANSI_A), flags: .maskCommand)
        Thread.sleep(forTimeInterval: 0.025)
        postKeyChord(keyCode: CGKeyCode(kVK_Delete))
        Thread.sleep(forTimeInterval: 0.08)
        if let scratchFileURL {
            try? Data().write(to: scratchFileURL, options: .atomic)
        }
    }

    func readField() -> String {
        if let pid = appPID, let axText = readFocusedAXText(pid: pid), !axText.isEmpty {
            return axText
        }
        if let scratchFileURL,
           let fileText = try? String(contentsOf: scratchFileURL, encoding: .utf8),
           !fileText.isEmpty {
            return fileText
        }
        return ""
    }

    func cleanup() {
        if let pid = appPID, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated {
            app.activate(options: [.activateIgnoringOtherApps])
            Thread.sleep(forTimeInterval: 0.05)
            // Clear buffer before closing tab so the IDE does not block on an unsaved-changes prompt.
            postKeyChord(keyCode: CGKeyCode(kVK_ANSI_A), flags: .maskCommand)
            Thread.sleep(forTimeInterval: 0.02)
            postKeyChord(keyCode: CGKeyCode(kVK_Delete))
            Thread.sleep(forTimeInterval: 0.03)
            postKeyChord(keyCode: CGKeyCode(kVK_ANSI_W), flags: .maskCommand)
            Thread.sleep(forTimeInterval: 0.05)
        }
        if let scratchDirectory {
            try? FileManager.default.removeItem(at: scratchDirectory)
        }
        scratchDirectory = nil
        scratchFileURL = nil
        appPID = nil
    }

    private func findTargetApplication() -> NSRunningApplication? {
        if let byBundle = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first {
            return byBundle
        }
        return NSWorkspace.shared.runningApplications.first { $0.localizedName == appName }
    }
}

private func escapeAppleScriptString(_ raw: String) -> String {
    raw
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"")
}

private func postKeyChord(keyCode: CGKeyCode, flags: CGEventFlags = []) {
    let source = CGEventSource(stateID: .hidSystemState)
    source?.userData = 0
    for down in [true, false] {
        guard let event = CGEvent(
            keyboardEventSource: source,
            virtualKey: keyCode,
            keyDown: down
        ) else { continue }
        event.flags = flags
        event.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.012)
    }
}

private func enableManualAccessibility(pid: pid_t) {
    let appElement = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(appElement, 0.5)
    _ = AXUIElementSetAttributeValue(
        appElement,
        "AXManualAccessibility" as CFString,
        kCFBooleanTrue
    )
}

private func readFocusedAXText(pid: pid_t) -> String? {
    let appElement = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(appElement, 0.5)
    var focusedRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(
              appElement,
              kAXFocusedUIElementAttribute as CFString,
              &focusedRef
          ) == .success,
          let focusedRef,
          CFGetTypeID(focusedRef) == AXUIElementGetTypeID() else {
        return nil
    }
    let focused = unsafeBitCast(focusedRef, to: AXUIElement.self)
    AXUIElementSetMessagingTimeout(focused, 0.5)

    var valueRef: CFTypeRef?
    if AXUIElementCopyAttributeValue(focused, kAXValueAttribute as CFString, &valueRef) == .success,
       let text = valueRef as? String,
       !text.isEmpty {
        return text
    }

    var countRef: CFTypeRef?
    if AXUIElementCopyAttributeValue(focused, kAXNumberOfCharactersAttribute as CFString, &countRef) == .success,
       let count = countRef as? NSNumber,
       count.intValue > 0 {
        var range = CFRange(location: 0, length: count.intValue)
        if let rangeValue = AXValueCreate(.cfRange, &range) {
            var rangedRef: CFTypeRef?
            if AXUIElementCopyParameterizedAttributeValue(
                   focused,
                   kAXStringForRangeParameterizedAttribute as CFString,
                   rangeValue,
                   &rangedRef
               ) == .success,
               let text = rangedRef as? String {
                return text
            }
        }
    }
    return nil
}

/// Makes `window` key and orders it front through DevTypeSafety's ObjC `@catch`: an
/// `NSException` raised by a window-ordering observer must not unwind through Swift and abort
/// the benchmark (see DevTypeSafety.h). A caught exception is reported on stderr.
private func orderFrontCatchingException(_ window: NSWindow?) {
    guard let window, let raised = DTMakeKeyAndOrderFrontCatchingException(window) else { return }
    FileHandle.standardError.write(
        Data("[BaselineBench] window ordering raised \(raised.name.rawValue): \(raised.reason ?? "")\n".utf8)
    )
}
