import AppKit
import BaselineBenchCore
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

/// Makes `window` key and orders it front through DevTypeSafety's ObjC `@catch`: an
/// `NSException` raised by a window-ordering observer must not unwind through Swift and abort
/// the benchmark (see DevTypeSafety.h). A caught exception is reported on stderr.
private func orderFrontCatchingException(_ window: NSWindow?) {
    guard let window, let raised = DTMakeKeyAndOrderFrontCatchingException(window) else { return }
    FileHandle.standardError.write(
        Data("[BaselineBench] window ordering raised \(raised.name.rawValue): \(raised.reason ?? "")\n".utf8)
    )
}
