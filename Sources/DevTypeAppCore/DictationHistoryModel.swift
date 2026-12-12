import AppKit
import ExpanderEngine
import Foundation

extension Notification.Name {
    /// Posted on main when voice dictation history changes (new dictation, delivery, delete, clear, or retention prune).
    static let devTypeVoiceHistoryDidChange = Notification.Name("devtype.voice.historyDidChange")
}

/// Filter applied to the Dictation History session list.
enum DictationHistoryFilter: Int, CaseIterable, Equatable, Sendable {
    case all = 0
    case delivered = 1
    case undelivered = 2

    var localizationKey: String {
        switch self {
        case .all: return "voice.history.filter.all"
        case .delivered: return "voice.history.filter.delivered"
        case .undelivered: return "voice.history.filter.undelivered"
        }
    }
}

/// Transcript version displayed in the Dictation History detail pane.
enum DictationHistoryTranscriptMode: Int, CaseIterable, Equatable, Sendable {
    case final = 0
    case raw = 1

    var localizationKey: String {
        switch self {
        case .final: return "voice.history.transcript.final"
        case .raw: return "voice.history.transcript.raw"
        }
    }
}

/// Presentation model for a single session in Dictation History.
struct DictationHistoryItem: Equatable, Identifiable {
    let session: RecoverableVoiceSession
    let targetAppName: String
    let targetBundleIdentifier: String?
    let finalText: String?
    let rawText: String?
    let preferredText: String
    let previewLine: String

    var id: VoiceSessionID { session.id }
    var createdAt: Date { session.snapshot.createdAt }
    var isDelivered: Bool { session.isDelivered }
    var characterCount: Int { preferredText.count }

    var hasFinalText: Bool { finalText != nil }
    var hasRawText: Bool { rawText != nil }

    func text(for mode: DictationHistoryTranscriptMode) -> String {
        switch mode {
        case .final:
            return finalText ?? rawText ?? preferredText
        case .raw:
            return rawText ?? finalText ?? preferredText
        }
    }

    init(
        session: RecoverableVoiceSession,
        appNameResolver: (String) -> String? = DictationHistoryAppIdentity.resolveAppName(forBundleID:),
        unknownAppLabel: String = LocalizationManager.shared.s("voice.history.unknownApp")
    ) {
        self.session = session
        let bundleID = session.snapshot.targetLease.bundleIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanBundleID = (bundleID?.isEmpty == false) ? bundleID : nil
        self.targetBundleIdentifier = cleanBundleID
        if let cleanBundleID {
            if let resolved = appNameResolver(cleanBundleID)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !resolved.isEmpty {
                self.targetAppName = resolved
            } else {
                self.targetAppName = cleanBundleID
            }
        } else {
            self.targetAppName = unknownAppLabel
        }

        let trimmedFinal = session.finalTranscript?.text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRaw = session.rawTranscript?.text
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.finalText = (trimmedFinal?.isEmpty == false) ? trimmedFinal : nil
        self.rawText = (trimmedRaw?.isEmpty == false) ? trimmedRaw : nil
        self.preferredText = self.finalText ?? self.rawText ?? ""
        self.previewLine = Self.makeFirstLinePreview(from: self.preferredText)
    }

    static func makeFirstLinePreview(from text: String, maxLength: Int = 140) -> String {
        let firstLine = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        let collapsed = firstLine
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(maxLength)) + "…"
    }

    static func == (lhs: DictationHistoryItem, rhs: DictationHistoryItem) -> Bool {
        lhs.id == rhs.id
            && lhs.isDelivered == rhs.isDelivered
            && lhs.targetAppName == rhs.targetAppName
            && lhs.finalText == rhs.finalText
            && lhs.rawText == rhs.rawText
    }
}

/// Resolves a human-readable application name from a bundle identifier without blocking IPC.
enum DictationHistoryAppIdentity {
    static func resolveAppName(forBundleID bundleID: String) -> String? {
        if let running = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID)
            .first(where: { !($0.localizedName?.isEmpty ?? true) }),
           let name = running.localizedName {
            return name
        }
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            if let bundle = Bundle(url: appURL),
               let displayName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                   ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String),
               !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return displayName
            }
            let fileName = appURL.deletingPathExtension().lastPathComponent
            if !fileName.isEmpty {
                return fileName
            }
        }
        return nil
    }
}

/// Pure local filtering and search projection for Dictation History.
struct DictationHistoryProjection {
    let items: [DictationHistoryItem]

    init(
        allItems: [DictationHistoryItem],
        filter: DictationHistoryFilter,
        query: String
    ) {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        items = allItems.filter { item in
            switch filter {
            case .all:
                break
            case .delivered:
                guard item.isDelivered else { return false }
            case .undelivered:
                guard !item.isDelivered else { return false }
            }

            guard !trimmedQuery.isEmpty else { return true }
            if item.preferredText.localizedCaseInsensitiveContains(trimmedQuery) {
                return true
            }
            if let raw = item.rawText, raw.localizedCaseInsensitiveContains(trimmedQuery) {
                return true
            }
            if item.targetAppName.localizedCaseInsensitiveContains(trimmedQuery) {
                return true
            }
            if let bundleID = item.targetBundleIdentifier,
               bundleID.localizedCaseInsensitiveContains(trimmedQuery) {
                return true
            }
            return false
        }
    }
}

/// Keeps `ActivityHistoryStore` synchronized when voice sessions are deleted, delivered, or cleared.
enum DictationHistoryActivityCleanup {
    static func removeActivityEvents(
        for sessionID: VoiceSessionID,
        in store: ActivityHistoryStore = .shared
    ) {
        let reference = sessionID.description
        for event in store.recentEvents() where event.referenceID == reference {
            _ = store.remove(id: event.id)
        }
    }

    static func removeAllVoiceRecoveryActivityEvents(
        in store: ActivityHistoryStore = .shared
    ) {
        for event in store.recentEvents() where event.action == .reviewRecoveredVoice {
            _ = store.remove(id: event.id)
        }
    }
}
