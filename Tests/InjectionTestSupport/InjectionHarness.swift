// Empty in a plain release build; see the InjectionTestSupport target in Package.swift.
#if DEBUG || DEVTYPE_BENCH_ONLY
import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import XCTest
@testable import ExpanderEngine

/// The one place a test stands up the whole of `TextInjectionPipeline` against a world it owns.
///
/// Nothing here reaches the machine the tests run on. The pasteboard is a uniquely named private
/// board, every key the pipeline posts goes to a recorder (`HIDKeyPoster.CommandEventIO` is the
/// chokepoint for backspaces, arrows, unicode, trailing keys and ⌘V alike), and what the pipeline
/// asks the system — trust, Secure Input, the frontmost app, the focused element — is answered by
/// `Page`, a scripted accessibility tree. The recorder doubles as the host: a posted backspace
/// deletes in whichever element the page says is focused and a posted ⌘V inserts the private
/// board's text there, so a typed expansion really erases and really pastes against the page, and
/// a test says what went wrong by changing the page, not by stubbing the pipeline.
///
/// `log` is the ordered record of what happened — focus queries, backspaces, ⌘V, keeps — because
/// most of what the pipeline guarantees is an order (wait, then query, then erase, then paste).
final class InjectionHarness {

    // MARK: - The scripted world

    /// One page of elements: which is focused and what each reports.
    final class Page {
        var focused: AXUIElement?
        var values: [String: String] = [:]
        var selections: [String: NSRange] = [:]
        var frames: [String: CGRect] = [:]
        var roles: [String: String] = [:]
        var pids: [String: pid_t] = [:]
        /// Host-published identity (`AXDOMIdentifier` and the rest) — what tells a WebKit node swap
        /// of the same control from another control at the same frame. See `ControlIdentity`.
        var attributes: [String: ControlIdentity.Attributes] = [:]
        var unreadable: Set<String> = []
        /// Runs after the verifier reads an element's text (count, range, substring or whole
        /// observation) and before the next read: where a test lets the host change the tree only
        /// once DevType has seen what is there. Handed the page, so it never retains the harness.
        var onRead: (Page, AXUIElement) -> Void = { _, _ in }

        func key(_ element: AXUIElement) -> String { String(describing: element) }

        func value(of element: AXUIElement) -> String? { values[key(element)] }

        /// Answers one text read of `element`, then tells `onRead` it happened.
        private func reading<T>(_ element: AXUIElement, _ answer: () -> T) -> T {
            let result = answer()
            onRead(self, element)
            return result
        }

        /// What a reader of `element` sees right now.
        func access() -> DeliveryVerifier.TextAccess {
            // A posted paste re-reads the field after the test has dropped the harness
            // (`scheduleDeferredPasteReverify`). A weak page answers "nothing" then;
            // unowned crashed the next test in the process.
            .init(
                focusedElement: { [weak self] in self?.focused },
                numberOfCharacters: { [weak self] element in
                    guard let self else { return nil }
                    return self.reading(element) {
                        guard !self.unreadable.contains(self.key(element)) else { return nil }
                        return self.values[self.key(element)].map { ($0 as NSString).length }
                    }
                },
                selectedRange: { [weak self] element in
                    guard let self else { return nil }
                    return self.reading(element) {
                        self.unreadable.contains(self.key(element)) ? nil : self.selections[self.key(element)]
                    }
                },
                stringForRange: { [weak self] element, range in
                    guard let self else { return nil }
                    return self.reading(element) {
                        guard !self.unreadable.contains(self.key(element)),
                              let value = self.values[self.key(element)] else { return nil }
                        let text = value as NSString
                        guard range.location >= 0, NSMaxRange(range) <= text.length else { return nil }
                        return text.substring(with: range)
                    }
                },
                observation: { [weak self] element in
                    guard let self else {
                        return .init(value: nil, selectedText: nil, selectedRange: nil, target: element)
                    }
                    return self.reading(element) {
                        let k = self.key(element)
                        if self.unreadable.contains(k) {
                            return .init(value: nil, selectedText: nil, selectedRange: nil, target: element)
                        }
                        let range = self.selections[k]
                        return .init(value: self.values[k], selectedText: nil,
                                     caretLocation: range?.location, selectedRange: range, target: element)
                    }
                },
                frame: { [weak self] element in
                    guard let self else { return nil }
                    return self.frames[self.key(element)]
                },
                role: { [weak self] element in
                    guard let self else { return nil }
                    return self.roles[self.key(element)]
                },
                pid: { [weak self] element in
                    guard let self else { return nil }
                    return self.pids[self.key(element)]
                },
                attributes: { [weak self] element in
                    guard let self else { return .none }
                    return self.attributes[self.key(element)] ?? .none
                }
            )
        }

        /// The erase guard's view of the same field.
        func eraseAccess() -> EraseExecutor.TextAccess {
            EraseExecutor.TextAccess(
                value: { [weak self] element in
                    guard let self else { return nil }
                    return self.unreadable.contains(self.key(element)) ? nil : self.values[self.key(element)]
                },
                selectedRange: { [weak self] element in
                    guard let self else { return nil }
                    return self.unreadable.contains(self.key(element)) ? nil : self.selections[self.key(element)]
                },
                stringForRange: { [weak self] element, range in
                    guard let self, let value = self.values[self.key(element)] else { return nil }
                    let text = value as NSString
                    guard range.location >= 0, NSMaxRange(range) <= text.length else { return nil }
                    return text.substring(with: range)
                },
                role: { [weak self] element in
                    guard let self else { return nil }
                    return self.roles[self.key(element)]
                },
                acceptsTextMutation: { _ in true }
            )
        }

        /// Types `text` into `element` at its caret, replacing what is selected.
        func insert(_ text: String, into element: AXUIElement) {
            let k = key(element)
            guard let value = values[k] else { return }
            let range = selections[k] ?? NSRange(location: (value as NSString).length, length: 0)
            let updated = (value as NSString).replacingCharacters(in: range, with: text)
            values[k] = updated
            selections[k] = NSRange(location: range.location + (text as NSString).length, length: 0)
        }

        /// One backspace: the selection if there is one, otherwise the grapheme before the caret.
        func deleteBackward(in element: AXUIElement) {
            let k = key(element)
            guard let value = values[k] else { return }
            let text = value as NSString
            var range = selections[k] ?? NSRange(location: text.length, length: 0)
            if range.length == 0 {
                guard range.location > 0 else { return }
                let previous = text.rangeOfComposedCharacterSequence(at: range.location - 1)
                range = previous
            }
            values[k] = text.replacingCharacters(in: range, with: "")
            selections[k] = NSRange(location: range.location, length: 0)
        }
    }

    /// One thing that happened, in order.
    enum Event: Equatable {
        /// The pipeline asked AX which element is focused.
        case focusQuery
        /// A delete key went out; the host acted on it (or dropped it).
        case backspace
        /// The ⌘V chord's V went out; the host pasted (or did not).
        case paste(landed: Bool)
        /// The chord's closing Command-up.
        case chordDone
        /// A key other than backspace and ⌘V: its virtual key code.
        case key(Int)
        /// The refused-replacement keeper was asked to hold this text.
        case keep(String)
        /// A scripted confirmer read the selection from the live field (`note(_:)`).
        case selectionRead
        /// The board still had this long to run on a previous payload's lease when the pipeline
        /// asked the focus query — nonzero means it did not wait for the board.
        case boardBusy(Bool)
        /// A continue-check or re-check read the live focused element (a re-check the pipeline
        /// makes on purpose, as opposed to the one resolution it threads).
        case focusRead
    }

    /// Lets a scripted collaborator (a confirmer's reads, say) put itself in the ordered log.
    func note(_ event: Event) { record(event) }

    // MARK: - Fixed cast

    let field = AXUIElementCreateApplication(5101)
    let window = AXUIElementCreateApplication(5102)
    let replacementNode = AXUIElementCreateApplication(5103)
    let elsewhere = AXUIElementCreateApplication(5104)
    let frame = CGRect(x: 40, y: 80, width: 600, height: 300)
    static let hostPID: pid_t = 900
    /// Unique per harness: the capability store the broker writes to (`AXWriteCapabilityStore.shared`)
    /// keys what it learns by bundle, so a shared name would let one test's run steer the next.
    static func makeHostBundleID() -> String { "dev.devtype.injection-harness.\(UUID().uuidString)" }

    // MARK: - Machine state the test scripts

    let page = Page()
    /// What the pipeline's gates are told about this process and this session.
    var trusted = true
    var secureInput = false
    var canPostEvents = true
    var shellLike = false
    var frontmostPID: pid_t? = InjectionHarness.hostPID
    var frontmostBundleID: String? = InjectionHarness.makeHostBundleID()

    // MARK: - What the test observes

    private(set) var log: [Event] = []
    /// When each `log` entry was made, on the monotonic clock the pipeline's own waits use.
    private(set) var stamps: [TimeInterval] = []

    private func record(_ event: Event) {
        log.append(event)
        stamps.append(InputClock.monotonicNow())
    }

    /// When the first (or `last`) matching event happened.
    func time(of event: Event, last: Bool = false) -> TimeInterval? {
        let indices = log.indices.filter { log[$0] == event }
        return (last ? indices.last : indices.first).map { stamps[$0] }
    }

    /// The log with milliseconds since the first entry — what a failing timing assertion prints.
    var timeline: String {
        guard let origin = stamps.first else { return "(empty)" }
        return zip(log, stamps).map { "\(Int(($1 - origin) * 1000))ms \($0)" }.joined(separator: ", ")
    }

    /// `log` without the probes (board state, live focus reads): the order things were done in.
    var order: [Event] {
        log.filter {
            switch $0 {
            case .boardBusy, .focusRead: return false
            default: return true
            }
        }
    }
    /// Live focus reads made after the last backspace — the looks the pipeline takes at the field
    /// once its trigger is gone.
    var focusReadsAfterTheErase: Int {
        guard let last = log.lastIndex(of: .backspace) else { return 0 }
        return log[(last + 1)...].filter { $0 == .focusRead }.count
    }
    /// How many focus queries were asked while a previous payload was still waiting to be read.
    var focusQueriesWhileBoardBusy: Int { log.filter { $0 == .boardBusy(true) }.count }
    var backspaces: Int { log.filter { $0 == .backspace }.count }
    var chords: Int { log.filter { $0 == .chordDone }.count }
    var kept: [String] { log.compactMap { if case .keep(let text) = $0 { text } else { nil } } }
    var toasts: [Bool] = []
    /// What the broker asked its target check, each time: whether it wanted the selection range and
    /// the focused element held to the captured ones. This is the policy a paste applies after a
    /// mutation of the field, as the broker states it.
    var targetChecks: [(checkRange: Bool, checkElement: Bool)] = []
    var focusQueries: Int { log.filter { $0 == .focusQuery }.count }
    /// What the board held at the instant the result was kept — the instant a miss is called.
    var boardAtKeep: [String?] = []
    var keepAnswer = true

    // MARK: - Host behaviour the test scripts

    /// Backspaces the host ignores before it starts deleting (a mirror that lags the keys).
    var hostDropsBackspaces = 0
    /// Whether a posted ⌘V inserts the board's text where focus is.
    var hostPastes = true
    /// Runs on every backspace, with the number of backspaces so far, after the host acted.
    var onBackspace: (InjectionHarness, Int) -> Void = { _, _ in }
    /// Runs after a key other than backspace, Command, or ⌘V is posted. Unicode inserts use
    /// key code 0, so a test can stop the poster after the first character of a typed insert.
    var onPostedKey: (InjectionHarness, Int) -> Void = { _, _ in }
    /// The next `canPost` answers no, once. Set from `onPostedKey` to stop a unicode burst
    /// while leaving the clipboard's own post allowed.
    var failTheNextPost = false
    /// Unicode key-downs (key code 0) insert their character into the focused field, which is
    /// what a real host does and the default log-only path does not.
    var landUnicodeKeys = false
    /// Runs on every live focus read the pipeline makes, before it is answered — where a test makes
    /// the world change between one continue-check and the next.
    var onFocusRead: (InjectionHarness) -> Void = { _ in }
    /// Runs once the first ⌘V chord is out — where a test lets the paste land, or focus slip.
    var afterPaste: (InjectionHarness) -> Void = { _ in }
    /// Marks the broker's pre-⌘V target check as failing without the page moving.
    var brokerRefusesTarget = false
    /// Set by a test once the target moved; the pipeline's continue-check then fails too.
    var targetMovedAfterPaste = false
    /// What the focus query answers; `nil` answers the page's focused element.
    var focusAnswer: (Int) -> AXContextChecker.FocusQueryResult? = { _ in nil }
    /// Whether the given focused element is a shell-like terminal context.
    var shellLikeContext: (FocusedElementSource) -> Bool = { _ in false }

    // MARK: - The wired system

    let board = NSPasteboard.withUniqueName()
    let imageStoreDirectory: URL
    let imageStore: ImageAttachmentStore
    let richTextStoreDirectory: URL
    let richTextStore: RichTextDocumentStore
    let broker: PasteboardBroker
    let poster: HIDKeyPoster
    let eraser: EraseExecutor
    let verifier: DeliveryVerifier
    let pipeline: TextInjectionPipeline
    let telemetry: InjectTelemetryLog
    private let defaults: UserDefaults
    private let suite: String

    struct NoLayout: KeyboardLayoutProviding {
        func currentSourceID() -> String? { nil }
        func keyCode(for character: Character) -> CGKeyCode? { nil }
    }

    private final class Box { weak var harness: InjectionHarness? }

    /// The broker's clock. Real until `leaveAnUnreadPayload` stops it or `scriptLeaseReadings` takes over.
    private var brokerNow: () -> TimeInterval = InputClock.monotonicNow

    /// Gate readings `scriptLeaseReadings` has not handed out yet.
    private(set) var scriptedLeaseReadingsLeft = 0

    /// Makes the unread payload on the board read as having `readings` seconds of lease left, one
    /// value per reading, and none after the last. Waiting for a real lease to run down to a
    /// window leaves that window to the machine's load; this leaves it to the test.
    func scriptLeaseReadings(_ readings: [TimeInterval]) {
        let previous = brokerNow
        let deadline = previous() + broker.publicationGateRemaining()
        var index = 0
        var releasedAt: TimeInterval?
        scriptedLeaseReadingsLeft = readings.count
        brokerNow = { [weak self] in
            if index < readings.count {
                defer { index += 1 }
                self?.scriptedLeaseReadingsLeft = readings.count - index - 1
                return deadline - readings[index]
            }
            let real = InputClock.monotonicNow()
            let since = releasedAt ?? real
            releasedAt = since
            return deadline + (real - since)
        }
    }

    /// - Parameters:
    ///   - selectionConfirmer: the replace confirmer; a test scripts it when the selection is the thing under test.
    init(
        selectionConfirmer: SelectionReplacementGuard.Confirmer = SelectionReplacementGuard.Confirmer(),
        trusted: Bool = true,
        secureInput: Bool = false,
        telemetry: InjectTelemetryLog = InjectTelemetryLog(),
        policyStore: AppInjectionPolicyStore = .shared,
        ax: AXTextWriter = .shared
    ) throws {
        self.trusted = trusted
        self.secureInput = secureInput
        self.telemetry = telemetry
        suite = "InjectionHarness.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        imageStoreDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("InjectionHarness-images-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: imageStoreDirectory, withIntermediateDirectories: true)
        imageStore = ImageAttachmentStore(directory: imageStoreDirectory)
        richTextStoreDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("InjectionHarness-richtext-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: richTextStoreDirectory, withIntermediateDirectories: true)
        richTextStore = RichTextDocumentStore(directory: richTextStoreDirectory)
        let box = Box()

        for element in [field, replacementNode, elsewhere] {
            let k = page.key(element)
            page.roles[k] = "AXTextArea"
            page.pids[k] = Self.hostPID
            page.frames[k] = frame
        }
        page.roles[page.key(window)] = "AXWindow"
        page.pids[page.key(window)] = Self.hostPID
        page.focused = field

        verifier = DeliveryVerifier(access: page.access())

        let board = board
        poster = HIDKeyPoster(
            commandEventIO: .init(
                canPost: {
                    guard let harness = box.harness, harness.canPostEvents else { return false }
                    // One refusal, consumed by the next check. A partial unicode insert stops
                    // on this without also refusing the clipboard recovery that follows.
                    if harness.failTheNextPost {
                        harness.failTheNextPost = false
                        return false
                    }
                    return true
                },
                post: { event in box.harness?.host(event) },
                pause: {}
            ),
            layout: KeyboardLayoutState(provider: NoLayout())
        )
        var brokerEnvironment = PasteboardBroker.Environment()
        brokerEnvironment.pasteboard = { board }
        brokerEnvironment.canPostEvents = { box.harness?.canPostEvents ?? false }
        brokerEnvironment.secureInputActive = { box.harness?.secureInput ?? false }
        brokerEnvironment.frontmostPID = { box.harness?.frontmostPID }
        brokerEnvironment.targetCurrent = { target, checkRange, checkElement in
            guard let harness = box.harness else { return false }
            harness.targetChecks.append((checkRange: checkRange, checkElement: checkElement))
            if harness.brokerRefusesTarget || harness.targetMovedAfterPaste { return false }
            return target.mismatch(
                pid: harness.frontmostPID, element: harness.page.focused, range: target.range,
                checkRange: false, checkElement: checkElement
            ) == nil
        }
        broker = PasteboardBroker(
            hid: poster,
            verifier: verifier,
            timing: InjectTimingStore(),
            policyStore: policyStore,
            telemetry: telemetry,
            now: { box.harness?.brokerNow() ?? InputClock.monotonicNow() },
            environment: brokerEnvironment
        )
        eraser = EraseExecutor(
            hid: poster, textAccess: page.eraseAccess(),
            settle: AXSettleRetry(isMainThread: { true }, sleep: { _ in }, scheduleOnMain: { _, work in work() })
        )

        var environment = TextInjectionPipeline.Environment()
        environment.isProcessTrusted = { box.harness?.trusted ?? false }
        environment.secureInputActive = { box.harness?.secureInput ?? false }
        environment.canPostEvents = { box.harness?.canPostEvents ?? false }
        environment.permissionSnapshot = {
            let harness = box.harness
            return PermissionSnapshot(
                canListenTap: true, canUseAX: harness?.trusted ?? false,
                canPostEvents: harness?.canPostEvents ?? false
            )
        }
        environment.frontmostApp = {
            .init(processIdentifier: box.harness?.frontmostPID, bundleIdentifier: box.harness?.frontmostBundleID)
        }
        environment.focusedElement = {
            guard let harness = box.harness else { return nil }
            harness.note(.focusRead)
            harness.onFocusRead(harness)
            return harness.page.focused
        }
        environment.focusedRole = { element in box.harness?.page.roles[box.harness?.page.key(element) ?? ""] }
        // A scripted element is a password field when its role says so; settability is "AX did not
        // answer", so the role decides whether a multi-segment target is an editable text element.
        environment.focusedElementSecure = { element in
            guard let harness = box.harness else { return true }
            return AXContextChecker.secureFieldRoles.contains(harness.page.roles[harness.page.key(element)] ?? "")
        }
        environment.acceptsTextMutation = { _ in nil }
        environment.imeMarkedText = { _ in false }
        environment.shellLikeContext = { focus in
            (box.harness?.shellLike ?? false) || (box.harness?.shellLikeContext(focus) ?? false)
        }
        environment.readClipboardString = {
            box.harness.flatMap { GuardedClipboardReader.readString(from: $0.broker) }
        }
        environment.expandGate = { canUseAX, _, focus in
            let allowed = canUseAX && box.harness?.trusted == true
            let reason = allowed ? "ok" : "AXIsProcessTrusted false — expand blocked (fail-closed)"
            let snapshot = DiagnosticReport.ExpandGateSnapshot(
                canUseAX: canUseAX, axTrusted: box.harness?.trusted ?? false,
                focusedAvailable: focus.element != nil, isSecureField: false, hasIMEMarkedText: false,
                shouldBlockExpand: !allowed, blockReason: reason,
                focusedRole: focus.element.flatMap { box.harness?.page.roles[box.harness?.page.key($0) ?? ""] }
            )
            return AXContextChecker.ExpandGateDecision(
                shouldBlock: !allowed, reason: reason, snapshot: snapshot, focus: focus
            )
        }

        var keeper: ((String) -> Bool)!
        var focusQuery: ((@escaping (AXContextChecker.FocusQueryResult) -> Void) -> Void)!
        pipeline = TextInjectionPipeline(
            defaults: defaults,
            selectionConfirmer: selectionConfirmer,
            keepRefusedReplacement: { keeper($0) },
            focusQuery: { completion in focusQuery(completion) },
            clipboard: broker,
            verifier: verifier,
            deliveryTrust: { _, _ in true },
            environment: environment,
            hid: poster,
            ax: ax,
            eraser: eraser,
            telemetry: telemetry,
            policyStore: policyStore,
            imageStore: imageStore,
            richTextStore: richTextStore
        )
        keeper = { [weak self] text in
            guard let self else { return false }
            self.boardAtKeep.append(self.board.string(forType: .string))
            self.record(.keep(text))
            return self.keepAnswer
        }
        focusQuery = { [weak self] completion in
            guard let self else {
                completion(.missing)
                return
            }
            self.record(.focusQuery)
            self.record(.boardBusy(self.broker.publicationGateRemaining() > 0))
            let index = self.focusQueries
            if let scripted = self.focusAnswer(index) {
                completion(scripted)
            } else if let element = self.page.focused {
                completion(.available(element))
            } else {
                completion(.missing)
            }
        }
        box.harness = self
        pipeline.onReplaceNotLanded = { [weak self] copied in self?.toasts.append(copied) }
    }

    deinit {
        board.releaseGlobally()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: imageStoreDirectory)
        try? FileManager.default.removeItem(at: richTextStoreDirectory)
    }

    // MARK: - The host

    /// Every CGEvent the pipeline posts lands here, and the host acts on it.
    private func host(_ event: CGEvent) {
        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
        // A modifier key reports as a flags change, and the flags say which way it went.
        let down = code == kVK_Command ? event.flags.contains(.maskCommand) : event.type == .keyDown
        switch code {
        case kVK_Delete where down:
            let index = backspaces + 1
            record(.backspace)
            if index > hostDropsBackspaces, let focused = page.focused {
                page.deleteBackward(in: focused)
            }
            onBackspace(self, index)
        case kVK_ANSI_V where down && event.flags.contains(.maskCommand):
            var landed = false
            if hostPastes, let focused = page.focused, let text = board.string(forType: .string) {
                page.insert(text, into: focused)
                landed = true
            }
            record(.paste(landed: landed))
        case kVK_Command where !down:
            record(.chordDone)
            if chords == 1 { afterPaste(self) }
        case kVK_Delete, kVK_ANSI_V, kVK_Command:
            break
        default:
            if down {
                record(.key(code))
                if code == 0, landUnicodeKeys, let focused = page.focused {
                    var length = 0
                    var units = [UniChar](repeating: 0, count: 64)
                    event.keyboardGetUnicodeString(
                        maxStringLength: units.count,
                        actualStringLength: &length,
                        unicodeString: &units
                    )
                    if length > 0 {
                        let text = units.withUnsafeBufferPointer { buffer -> String in
                            guard let base = buffer.baseAddress else { return "" }
                            return String(utf16CodeUnits: base, count: min(length, units.count))
                        }
                        if !text.isEmpty { page.insert(text, into: focused) }
                    }
                }
                onPostedKey(self, code)
            }
        }
    }

    // MARK: - Scripting helpers

    /// Seeds the field with `text`, caret at the end.
    func seed(_ text: String, caret: Int? = nil, selection: Int = 0) {
        let k = page.key(field)
        page.values[k] = text
        page.selections[k] = NSRange(location: caret ?? (text as NSString).length, length: selection)
        page.focused = field
    }

    func resetLog() {
        log.removeAll()
        stamps.removeAll()
    }

    /// An earlier expansion's payload is on the board with its ⌘V already out and nobody has read
    /// it yet: the state that makes the next expansion wait. Returns once that ⌘V is out; the
    /// payload's residency runs from then. The host does not paste it into the field.
    ///
    /// The broker's clock stops here, so the payload stays inside its lease however slow the machine
    /// is. A paste that waits for that lease never finishes. `scriptLeaseReadings` ends the lease.
    func leaveAnUnreadPayload(in test: XCTestCase, text: String = "FIRST") {
        let stoppedAt = brokerNow()
        brokerNow = { stoppedAt }
        seedUserClipboard()
        let pastes = hostPastes
        hostPastes = false
        defer { hostPastes = pastes }
        var posted = false
        broker.pasteViaClipboard(
            text: text, expectedText: nil, baseline: nil, focus: .resolved(field), completeBeforeRestore: true
        ) { _ in posted = true }
        pump(in: test, timeout: 5, "the first payload's ⌘V") { posted }
    }

    /// Runs the main run loop in small steps until `condition` holds. XCTest's own waiter coalesces
    /// timers (a 50 ms poll fired every 125 ms under it), and every wait the pipeline owns is a
    /// main-queue timer, so a timing assertion measures the pipeline only when this spins the loop.
    func pump(
        in test: XCTestCase, timeout: TimeInterval = 10, _ what: String, until condition: () -> Bool
    ) {
        let deadline = InputClock.monotonicNow() + timeout
        while !condition(), InputClock.monotonicNow() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.002))
        }
        if !condition() { XCTFail("timed out after \(timeout) s waiting for \(what)") }
    }

    /// Publishes the user's own clipboard on the private board.
    func seedUserClipboard(_ text: String = "the user's own clipboard") {
        board.clearContents()
        board.setString(text, forType: .string)
    }

    /// Publishes deterministic multi-item, multi-representation payloads onto the isolated private
    /// board (`NSPasteboard.withUniqueName()`). Never touches `NSPasteboard.general`.
    @discardableResult
    func seedUserClipboardItems(_ items: [[NSPasteboard.PasteboardType: Data]]) -> Bool {
        Self.writeClipboardItems(items, to: board)
    }

    /// Writes `items` to `pasteboard` atomically via `NSPasteboardItem`s so tests and benchmarks
    /// can seed rich text, HTML, PNG images, promised types, and near-cap multi-item boards.
    @discardableResult
    static func writeClipboardItems(
        _ items: [[NSPasteboard.PasteboardType: Data]],
        to pasteboard: NSPasteboard
    ) -> Bool {
        pasteboard.clearContents()
        guard !items.isEmpty else { return true }
        var pasteboardItems: [NSPasteboardItem] = []
        pasteboardItems.reserveCapacity(items.count)
        for representations in items {
            let item = NSPasteboardItem()
            for (type, data) in representations.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                guard item.setData(data, forType: type) else { return false }
            }
            pasteboardItems.append(item)
        }
        return pasteboard.writeObjects(pasteboardItems)
    }

    /// Captures all current representations on `board` for before/after restore parity checks.
    /// Ignores nspasteboard.org marker types by default so parity assertions remain compatible
    /// with restore paths that prepend transient/auto-generated markers.
    func snapshotCurrentClipboardRepresentations(
        ignoring ignoredTypes: Set<NSPasteboard.PasteboardType> = InjectionHarness.defaultIgnoredClipboardTypes
    ) -> [[NSPasteboard.PasteboardType: Data]] {
        Self.readClipboardItems(from: board, ignoring: ignoredTypes)
    }

    /// Marker types plus the representation macOS derives on its own: writing plain text to a
    /// board makes AppKit offer `public.utf16-external-plain-text` too, so a board read back never
    /// equals the explicit types a fixture wrote.
    static let defaultIgnoredClipboardTypes: Set<NSPasteboard.PasteboardType> = [
        PasteboardBroker.transientType,
        PasteboardBroker.autoGeneratedType,
        PasteboardBroker.concealedType,
        NSPasteboard.PasteboardType("public.utf16-external-plain-text")
    ]

    static func readClipboardItems(
        from pasteboard: NSPasteboard,
        ignoring ignoredTypes: Set<NSPasteboard.PasteboardType> = InjectionHarness.defaultIgnoredClipboardTypes
    ) -> [[NSPasteboard.PasteboardType: Data]] {
        guard let items = pasteboard.pasteboardItems else { return [] }
        return items.compactMap { item in
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types where !ignoredTypes.contains(type) {
                if let data = item.data(forType: type) {
                    dict[type] = data
                }
            }
            return dict.isEmpty ? nil : dict
        }
    }

    /// Deterministic PNG-prefixed byte payload of exact `byteLength` (minimum 16 bytes) for
    /// reproducible clipboard snapshot/restore benchmarks without `NSBitmapImageRep` overhead.
    static func deterministicPNGData(byteLength: Int, seed: UInt8 = 0x2A) -> Data {
        let count = max(16, byteLength)
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        var bytes = [UInt8](repeating: 0, count: count)
        for index in 0..<signature.count {
            bytes[index] = signature[index]
        }
        for index in signature.count..<count {
            bytes[index] = UInt8((index &* 31 &+ Int(seed)) & 0xFF)
        }
        return Data(bytes)
    }

    /// Typical rich-text user clipboard fixture: 2 items carrying plain text, RTF, HTML, and a
    /// small PNG thumbnail (~36 KiB total).
    static func richTextClipboardFixture(
        plainText: String = "Quarterly engineering review — action items and benchmarks.",
        htmlText: String = "<p><strong>Quarterly engineering review</strong> — action items and benchmarks.</p>",
        rtfText: String = "{\\rtf1\\ansi{\\b Quarterly engineering review} — action items and benchmarks.}"
    ) -> [[NSPasteboard.PasteboardType: Data]] {
        [
            [
                .string: Data(plainText.utf8),
                .rtf: Data(rtfText.utf8),
                .html: Data(htmlText.utf8)
            ],
            [
                .string: Data("Attached diagram thumbnail".utf8),
                .png: deterministicPNGData(byteLength: 32 * 1_024, seed: 0x11)
            ]
        ]
    }

    /// Near-cap multi-item fixture exercising `PasteboardBroker.snapshotMaxItems` (8 items) and
    /// `PasteboardBroker.snapshotMaxBytes` (4 MiB) while staying safely below the cap so every
    /// item and representation must be snapshotted and restored identically.
    static func nearCapClipboardFixture(
        itemCount: Int = PasteboardBroker.snapshotMaxItems,
        targetTotalBytes: Int = PasteboardBroker.snapshotMaxBytes - 64 * 1_024
    ) -> [[NSPasteboard.PasteboardType: Data]] {
        let clampedItems = max(1, min(itemCount, PasteboardBroker.snapshotMaxItems))
        let clampedTotal = max(clampedItems * 1_024, min(targetTotalBytes, PasteboardBroker.snapshotMaxBytes))
        let perItemBudget = clampedTotal / clampedItems
        return (0..<clampedItems).map { index in
            let plain = Data("DevType near-cap clipboard item \(index) plain text payload.".utf8)
            let html = Data("<p>DevType near-cap clipboard item <em>\(index)</em> HTML payload.</p>".utf8)
            let rtf = Data("{\\rtf1\\ansi DevType near-cap clipboard item \(index) RTF payload.}".utf8)
            let textBytes = plain.count + html.count + rtf.count
            let pngBytes = max(64, perItemBudget - textBytes)
            return [
                .string: plain,
                .html: html,
                .rtf: rtf,
                .png: deterministicPNGData(byteLength: pngBytes, seed: UInt8((index + 1) * 17))
            ]
        }
    }

    /// Over-cap fixture (>8 items and >4 MiB) with skipped promised-file representations and
    /// redundant TIFF alongside PNG so `PasteboardBroker.snapshotRepresentations` exercises every
    /// filtering branch.
    static func overCapWithPromisedTypesClipboardFixture() -> [[NSPasteboard.PasteboardType: Data]] {
        let promisedContent = NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-content-type")
        let promisedURL = NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url")
        let promisedName = NSPasteboard.PasteboardType("com.apple.pasteboard.promised-suggested-file-name")
        // Typed steps: Swift 6.3 (Xcode 26.6, the hosted macos-26 runner) gives up on type-checking
        // this as one dictionary literal inside an untyped closure.
        let itemCount = PasteboardBroker.snapshotMaxItems + 2
        return (0..<itemCount).map { (index: Int) -> [NSPasteboard.PasteboardType: Data] in
            let pngSeed = UInt8((index + 3) * 19)
            let tiffByte = UInt8((index + 7) & 0xFF)
            var item: [NSPasteboard.PasteboardType: Data] = [:]
            item[.string] = Data("Over-cap clipboard item \(index)".utf8)
            item[.rtf] = Data("{\\rtf1\\ansi Over-cap item \(index)}".utf8)
            item[.png] = deterministicPNGData(byteLength: 700 * 1_024, seed: pngSeed)
            item[.tiff] = Data(repeating: tiffByte, count: 256 * 1_024)
            item[promisedContent] = Data("public.png".utf8)
            item[promisedURL] = Data("file:///tmp/promised-\(index).png".utf8)
            item[promisedName] = Data("promised-\(index).png".utf8)
            return item
        }
    }

    // MARK: - Runs

    struct Run {
        var outcome: PermissionCoordinator.InjectOutcome?
        var text: String?
    }

    /// One typed expansion: the trigger is in the field, the tap swallowed nothing, and the
    /// pipeline is asked to erase it and paste `result`. The page is seeded as `lead + trigger`.
    @discardableResult
    func typeExpansion(
        in test: XCTestCase,
        trigger: String = "`slm",
        lead: String = "say: ",
        result: String = "Sincerely, Slim",
        erasing: Bool = true,
        swallowed: SwallowedKey = .notSwallowed,
        cursorFromEnd: Int? = nil,
        trailingKeys: [String] = [],
        replayKeptDelimiter: Bool = false,
        operationStillOurs: @escaping () -> Bool = { true },
        timeout: TimeInterval = 10
    ) -> Run {
        // An insert at the caret (`erasing: false`) has no trigger in the field to remove.
        seed(erasing ? lead + trigger : lead)
        var outcome: PermissionCoordinator.InjectOutcome?
        var finished = false
        pipeline.inject(
            snippet: SnippetModel(title: "Slim", triggerKeyword: trigger, replacementText: result),
            triggerLength: erasing ? (trigger as NSString).length : 0,
            swallowed: swallowed,
            erasePlan: erasing ? ErasePlan(text: trigger) : .empty,
            preResolvedText: result,
            preResolvedCursorOffset: cursorFromEnd.map { (result as NSString).length - $0 },
            trailingKeys: trailingKeys,
            shouldContinue: { [weak self] in
                guard let self else { return false }
                return !self.targetMovedAfterPaste && operationStillOurs()
            },
            targetFocus: .resolved(field),
            replayKeptDelimiter: replayKeptDelimiter,
            completion: { outcome = $0; finished = true }
        )
        pump(in: test, timeout: timeout, "the typed expansion to finish") { finished }
        return Run(outcome: outcome, text: page.value(of: field))
    }

    /// A whole replace through `inject`: the selection is confirmed on the live field first (by the
    /// harness's `selectionConfirmer`), then the result is pasted over it.
    @discardableResult
    func injectReplace(
        in test: XCTestCase, original: String, result: String, timeout: TimeInterval = 10
    ) -> PermissionCoordinator.InjectOutcome? {
        var outcome: PermissionCoordinator.InjectOutcome?
        var finished = false
        pipeline.inject(
            snippet: SnippetModel(title: "AI", triggerKeyword: "", replacementText: result),
            triggerLength: 0,
            swallowed: .notSwallowed,
            erasePlan: .empty,
            preResolvedText: result,
            secureClipboardPaste: true,
            targetFocus: .resolved(field),
            replacingSelection: SelectionReplacement(original: original)
        ) {
            outcome = $0
            finished = true
        }
        pump(in: test, timeout: timeout, "the replace to finish") { finished }
        return outcome
    }

    /// One replace through the secure-paste path: the selection is already confirmed, only the
    /// ⌘V and what is read back remain.
    @discardableResult
    func replaceSelection(
        in test: XCTestCase,
        result: String,
        replacesSelection: Bool = true,
        operationStillOurs: @escaping () -> Bool = { true },
        timeout: TimeInterval = 10
    ) -> PermissionCoordinator.InjectOutcome? {
        seedUserClipboard()
        var outcome: PermissionCoordinator.InjectOutcome?
        var finished = false
        pipeline.injectSecureClipboardPasteOnMain(
            snippet: SnippetModel(title: "AI", triggerKeyword: "", replacementText: result),
            clipboardOverride: nil,
            swallowed: .notSwallowed,
            preResolvedText: result,
            trailingKeys: [],
            snippetLookup: nil,
            focus: .resolved(field),
            replacesSelection: replacesSelection,
            shouldContinue: { [weak self] in
                guard let self else { return false }
                return !self.targetMovedAfterPaste && operationStillOurs()
            },
            operationIsCurrent: operationStillOurs,
            completion: { outcome = $0; finished = true }
        )
        pump(in: test, timeout: timeout, "the replace to finish") { finished }
        return outcome
    }
}
#endif
