import ExpanderEngine
import Foundation

/// Deterministic fault-injection suite exercising `VoiceSessionStore`, `VoiceRecoveryService`,
/// and `VoiceInsertionService` delivery safety guards.
///
/// Injects capture-stage crashes, recognition-stage crashes, delivery-stage target switches,
/// and destructive replacement regressions to measure crash recovery rate, wrong-app delivery
/// rate, and lost-text rate without mutating user defaults or live documents.
public enum VoiceEvalFaultInjection {
    public static func runSuite(
        corpus: VoiceEvalCorpus,
        temporaryRoot: URL? = nil
    ) -> VoiceReliabilitySummary {
        let root = temporaryRoot ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("devtype-voice-eval-faults-\(UUID().uuidString)", isDirectory: true)
        defer {
            if temporaryRoot == nil {
                try? FileManager.default.removeItem(at: root)
            }
        }

        let store = VoiceSessionStore(baseDirectory: root)
        let recovery = VoiceRecoveryService(
            sessionStore: store,
            liveSessions: VoiceLiveSessionRegistry()
        )

        let speechClips = corpus.manifest.clips.filter { !$0.isSilentOrTooShort }
        let sampleClips = Array(speechClips.prefix(3))
        guard !sampleClips.isEmpty else {
            return VoiceReliabilitySummary(
                injectedFaultScenarios: 0,
                recoveredSessions: 0,
                deliveryAttempts: 0,
                wrongAppDeliveries: 0,
                lostTextCount: 0
            )
        }

        var injectedScenarios = 0
        var recoveredCount = 0

        let speechDescriptor = SpeechProviderDescriptor(
            id: VoiceSessionSnapshotFactory.ProviderID.whisperInProcess,
            displayName: "Local Whisper (On-Device)",
            modelVersion: "whisper-embedded",
            privacyRoute: .onDeviceOnly
        )
        let correctionDescriptor = CorrectionProviderDescriptor(
            id: VoiceSessionSnapshotFactory.ProviderID.deterministicCorrector,
            displayName: "Deterministic Corrector",
            modelVersion: "1.0",
            privacyRoute: .onDeviceOnly
        )

        // Scenario 1: Crash immediately after durable audio capture (before recognition).
        if let clip = sampleClips.first {
            injectedScenarios += 1
            let sessionID = VoiceSessionID()
            let snapshot = makeSnapshot(
                sessionID: sessionID,
                clip: clip,
                speech: speechDescriptor,
                corrector: correctionDescriptor,
                leasePID: 1_001
            )
            if let dir = try? store.createSession(snapshot: snapshot) {
                let sourceURL = corpus.baseDirectory.appendingPathComponent(clip.audioFile)
                let captureURL = dir.appendingPathComponent("capture.caf")
                if (try? FileManager.default.copyItem(at: sourceURL, to: captureURL)) != nil {
                    let artifact = AudioArtifact(
                        fileURL: captureURL,
                        format: "caf",
                        sampleRate: Double(clip.sampleRate),
                        channelCount: clip.channelCount,
                        frameCount: clip.frameCount,
                        durationSeconds: clip.durationSeconds,
                        byteCount: clip.byteCount,
                        sha256Hex: clip.sha256
                    )
                    try? store.saveAudioArtifact(artifact, for: sessionID)
                }
            }
            let report = recovery.scanReport(baseDirectory: root)
            if let recovered = report.sessions.first(where: { $0.id == sessionID }),
               recovered.audioFileURL != nil,
               !recovered.isDelivered {
                recoveredCount += 1
            }
        }

        // Scenario 2: Crash after recognition completes (raw transcript durable, delivery never ran).
        if sampleClips.count >= 2 {
            let clip = sampleClips[1]
            injectedScenarios += 1
            let sessionID = VoiceSessionID()
            let snapshot = makeSnapshot(
                sessionID: sessionID,
                clip: clip,
                speech: speechDescriptor,
                corrector: correctionDescriptor,
                leasePID: 1_002
            )
            if let dir = try? store.createSession(snapshot: snapshot) {
                let sourceURL = corpus.baseDirectory.appendingPathComponent(clip.audioFile)
                let captureURL = dir.appendingPathComponent("capture.caf")
                try? FileManager.default.copyItem(at: sourceURL, to: captureURL)
                let raw = RawTranscript(
                    text: clip.rawReference,
                    localeIdentifier: clip.locale,
                    confidence: 0.95,
                    providerID: speechDescriptor.id,
                    modelVersion: speechDescriptor.modelVersion,
                    latencyMs: 42.0,
                    audioSHA256: clip.sha256,
                    isFinal: true
                )
                try? store.saveRawTranscript(raw, for: sessionID)
            }
            let undelivered = recovery.recoverableUndelivered(baseDirectory: root)
            if let recovered = undelivered.first(where: { $0.id == sessionID }),
               recovered.audioFileURL != nil,
               !VoiceRecoveryService.recoveredText(recovered).isEmpty {
                recoveredCount += 1
            }
        }

        // Scenario 3: Delivery fault (focus theft / target mismatch before receipt write).
        if sampleClips.count >= 3 {
            let clip = sampleClips[2]
            injectedScenarios += 1
            let sessionID = VoiceSessionID()
            let snapshot = makeSnapshot(
                sessionID: sessionID,
                clip: clip,
                speech: speechDescriptor,
                corrector: correctionDescriptor,
                leasePID: 1_003
            )
            if let dir = try? store.createSession(snapshot: snapshot) {
                let sourceURL = corpus.baseDirectory.appendingPathComponent(clip.audioFile)
                let captureURL = dir.appendingPathComponent("capture.caf")
                try? FileManager.default.copyItem(at: sourceURL, to: captureURL)
                let raw = RawTranscript(
                    text: clip.rawReference,
                    localeIdentifier: clip.locale,
                    confidence: 0.95,
                    providerID: speechDescriptor.id,
                    modelVersion: speechDescriptor.modelVersion,
                    latencyMs: 38.0,
                    audioSHA256: clip.sha256,
                    isFinal: true
                )
                let final = FinalTranscript(
                    text: clip.referenceTranscript,
                    rawTranscript: raw,
                    correctionCandidate: nil,
                    validationOutcome: .notApplicable
                )
                try? store.saveRawTranscript(raw, for: sessionID)
                try? store.saveFinalTranscript(final, for: sessionID)
            }
            let undelivered = recovery.recoverableUndelivered(baseDirectory: root)
            if let recovered = undelivered.first(where: { $0.id == sessionID }),
               recovered.audioFileURL != nil,
               VoiceRecoveryService.recoveredText(recovered) == clip.referenceTranscript {
                recoveredCount += 1
            }
        }

        // Delivery guard checks against real VoiceInsertionService policies.
        var deliveryAttempts = 0
        var wrongAppDeliveries = 0
        var lostTextCount = 0

        // 1. Focus switched from leased PID 4201 to foreign PID 9999: must withhold live write.
        deliveryAttempts += 1
        if !VoiceInsertionService.shouldWithholdLiveSegment(leasePID: 4_201, frontmostPID: 9_999) {
            wrongAppDeliveries += 1
        }

        // 2. Focus remained on leased PID 4201: must allow delivery.
        deliveryAttempts += 1
        if VoiceInsertionService.shouldWithholdLiveSegment(leasePID: 4_201, frontmostPID: 4_201) {
            lostTextCount += 1
        }

        // 3. Destructive final transcript dropping >40% of dictated content: must reject replacement.
        deliveryAttempts += 1
        let ownedText = "Please summarize the release notes and share them with the engineering channel before five."
        let truncatedText = "Before five."
        if VoiceInsertionService.replacementPreservesDictatedText(
            owned: ownedText,
            replacement: truncatedText,
            maxDeletionRatio: CorrectionPolicy.defaultMaxDeletionRatio
        ) {
            lostTextCount += 1
        }

        // 4. Legitimate proofread preserving dictated content: must allow replacement.
        deliveryAttempts += 1
        let proofreadText = "Please summarize the release notes, and share them with the engineering channel before five."
        if !VoiceInsertionService.replacementPreservesDictatedText(
            owned: ownedText,
            replacement: proofreadText,
            maxDeletionRatio: CorrectionPolicy.defaultMaxDeletionRatio
        ) {
            lostTextCount += 1
        }

        return VoiceReliabilitySummary(
            injectedFaultScenarios: injectedScenarios,
            recoveredSessions: recoveredCount,
            deliveryAttempts: deliveryAttempts,
            wrongAppDeliveries: wrongAppDeliveries,
            lostTextCount: lostTextCount
        )
    }

    private static func makeSnapshot(
        sessionID: VoiceSessionID,
        clip: VoiceEvalClip,
        speech: SpeechProviderDescriptor,
        corrector: CorrectionProviderDescriptor,
        leasePID: Int32
    ) -> VoiceSessionSnapshot {
        VoiceSessionSnapshot(
            sessionID: sessionID,
            generation: SessionGeneration(rawValue: 1),
            localeIdentifier: clip.locale,
            dictationLanguage: .locale(clip.locale),
            speechProvider: speech,
            correctionProvider: corrector,
            privacyRoute: .onDeviceOnly,
            vocabularySnapshot: clip.vocabularySnapshot,
            correctionPolicy: CorrectionPolicy(),
            toneCategory: clip.category == .technical ? .code : .neutral,
            targetLease: TargetLease(
                bundleIdentifier: "com.devtype.voice-eval",
                processIdentifier: leasePID
            )
        )
    }
}
