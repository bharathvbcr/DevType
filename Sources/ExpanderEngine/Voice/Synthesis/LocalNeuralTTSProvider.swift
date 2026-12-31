import Foundation

/// Loopback HTTP adapter for local neural TTS servers (such as Kokoro-FastAPI, Piper HTTP
/// wrappers, or OpenAI-compatible speech endpoints on `127.0.0.1`).
///
/// Reuses `LocalEndpointSecurity` for loopback-only host enforcement, credential refusal,
/// redirect refusal, proxy bypass, and streaming response byte ceilings. Never writes audio
/// responses to disk and never bundles model weights or spawns background daemons.
public final class LocalNeuralTTSProvider: SpeechSynthesizer, @unchecked Sendable {
    typealias Transport = @Sendable (URLRequest, Int) async throws -> (Data, URLResponse)

    public static let defaultReadinessTimeout: TimeInterval = 2.0
    public static let defaultCatalogTimeout: TimeInterval = 5.0
    public static let defaultSynthesisTimeout: TimeInterval = 30.0

    public let descriptor: SynthesisProviderDescriptor
    public let readinessTimeout: TimeInterval
    public let catalogTimeout: TimeInterval
    public let synthesisTimeout: TimeInterval

    private let endpointOverride: URL?
    private let maximumResponseBytes: Int
    private let transport: Transport
    private let safetyGate: SynthesisSafetyGate
    private let lock = NSLock()
    private var activeTasks: [VoiceSessionID: Task<SynthesizedAudio, Error>] = [:]

    /// Resolved per call so a Preferences change takes effect without relaunching.
    public var endpointURL: URL { endpointOverride ?? VoicePreferences.localTTSEndpoint }

    public convenience init(
        endpointURL: URL? = nil,
        readinessTimeout: TimeInterval = LocalNeuralTTSProvider.defaultReadinessTimeout,
        catalogTimeout: TimeInterval = LocalNeuralTTSProvider.defaultCatalogTimeout,
        synthesisTimeout: TimeInterval = LocalNeuralTTSProvider.defaultSynthesisTimeout,
        maximumResponseBytes: Int = LocalEndpointSecurity.maximumSynthesisResponseBytes,
        safetyGate: SynthesisSafetyGate = .live
    ) {
        self.init(
            endpointURL: endpointURL,
            readinessTimeout: readinessTimeout,
            catalogTimeout: catalogTimeout,
            synthesisTimeout: synthesisTimeout,
            maximumResponseBytes: maximumResponseBytes,
            safetyGate: safetyGate,
            transport: { request, maxBytes in
                let deadline = request.timeoutInterval > 0
                    ? Date().addingTimeInterval(request.timeoutInterval)
                    : nil
                return try await LocalEndpointSecurity.data(
                    for: request,
                    maximumResponseBytes: maxBytes,
                    deadline: deadline
                )
            }
        )
    }

    init(
        endpointURL: URL?,
        readinessTimeout: TimeInterval = LocalNeuralTTSProvider.defaultReadinessTimeout,
        catalogTimeout: TimeInterval = LocalNeuralTTSProvider.defaultCatalogTimeout,
        synthesisTimeout: TimeInterval = LocalNeuralTTSProvider.defaultSynthesisTimeout,
        maximumResponseBytes: Int = LocalEndpointSecurity.maximumSynthesisResponseBytes,
        safetyGate: SynthesisSafetyGate = .live,
        transport: @escaping Transport
    ) {
        self.endpointOverride = endpointURL
        self.readinessTimeout = max(0.5, readinessTimeout)
        self.catalogTimeout = max(0.5, catalogTimeout)
        self.synthesisTimeout = max(1.0, synthesisTimeout)
        self.maximumResponseBytes = maximumResponseBytes
        self.safetyGate = safetyGate
        self.transport = transport
        self.descriptor = SynthesisProviderDescriptor(
            id: SynthesisProviderRegistry.ProviderID.localNeuralTTS,
            displayName: "Local Neural TTS",
            modelVersion: "local-neural-tts",
            privacyRoute: .localNetworkOnly,
            supportsVoiceCatalog: true,
            supportsStreaming: false
        )
    }

    /// Derives a lightweight loopback health/models probe URL from the configured speech endpoint.
    public static func readinessProbeURL(for endpoint: URL) -> URL? {
        guard let validated = try? LocalEndpointSecurity.validated(endpoint),
              var components = URLComponents(url: validated, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let path = components.path
        if let range = path.range(of: "/v1/audio/speech") {
            components.path = String(path[..<range.lowerBound]) + "/v1/models"
        } else if path.isEmpty || path == "/" {
            components.path = "/"
        } else {
            components.path = "/"
        }
        components.query = nil
        components.fragment = nil
        guard let url = components.url, LocalEndpointSecurity.isValid(url) else { return nil }
        return url
    }

    /// Derives a voice catalog URL for servers exposing `/v1/audio/voices`.
    public static func voiceCatalogURL(for endpoint: URL) -> URL? {
        guard let validated = try? LocalEndpointSecurity.validated(endpoint),
              var components = URLComponents(url: validated, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let path = components.path
        if let range = path.range(of: "/v1/audio/speech") {
            components.path = String(path[..<range.lowerBound]) + "/v1/audio/voices"
        } else {
            components.path = "/v1/audio/voices"
        }
        components.query = nil
        components.fragment = nil
        guard let url = components.url, LocalEndpointSecurity.isValid(url) else { return nil }
        return url
    }

    public func probe() async -> ProviderReadiness {
        let endpoint = endpointURL
        do {
            try LocalEndpointSecurity.validated(endpoint)
        } catch {
            return .requiresConfiguration(.invalidEndpointFormat)
        }

        guard let probeURL = Self.readinessProbeURL(for: endpoint) else {
            return .requiresConfiguration(.invalidEndpointFormat)
        }

        var request = URLRequest(url: probeURL)
        request.httpMethod = "GET"
        request.timeoutInterval = readinessTimeout

        do {
            let (_, response) = try await executeWithDeadline(
                request: request,
                maximumResponseBytes: LocalEndpointSecurity.maximumReadinessResponseBytes,
                budget: readinessTimeout
            )
            guard let http = response as? HTTPURLResponse,
                  !(300...399).contains(http.statusCode),
                  (200...299).contains(http.statusCode) else {
                return .temporarilyUnavailable(retryAfterSeconds: 5.0, reason: .endpointUnreachable)
            }
            let evidence = ProviderEvidence(
                providerID: descriptor.id,
                modelVersion: VoicePreferences.localTTSModel,
                probeTimestamp: Date(),
                capabilities: ["localLoopback", "neuralSynthesis"]
            )
            return .ready(evidence)
        } catch is CancellationError {
            return .temporarilyUnavailable(retryAfterSeconds: nil, reason: .endpointUnreachable)
        } catch let error as URLError where error.code == .timedOut {
            return .temporarilyUnavailable(retryAfterSeconds: 5.0, reason: .requestTimeout)
        } catch {
            return .temporarilyUnavailable(retryAfterSeconds: 5.0, reason: .endpointUnreachable)
        }
    }

    public func availableVoices() async -> [SynthesisVoiceDescriptor] {
        let endpoint = endpointURL
        guard (try? LocalEndpointSecurity.validated(endpoint)) != nil,
              let catalogURL = Self.voiceCatalogURL(for: endpoint) else {
            return []
        }

        var request = URLRequest(url: catalogURL)
        request.httpMethod = "GET"
        request.timeoutInterval = catalogTimeout

        do {
            let (data, response) = try await executeWithDeadline(
                request: request,
                maximumResponseBytes: LocalEndpointSecurity.maximumModelCatalogResponseBytes,
                budget: catalogTimeout
            )
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                return []
            }
            return Self.parseVoiceCatalog(data, providerID: descriptor.id)
        } catch {
            return []
        }
    }

    public func synthesize(_ request: SynthesisRequest) async throws -> SynthesizedAudio {
        // 1. Fail-closed privacy route and secret/secure-input checks BEFORE any URLRequest is built.
        guard request.privacyRoute.permits(descriptor.privacyRoute) else {
            throw VoiceFailure(
                stage: .synthesis,
                code: .noReadyProvider,
                providerID: descriptor.id,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .retryWithOtherProvider,
                redactedDetail: "Active privacy route refuses local loopback synthesis"
            )
        }

        try safetyGate.validate(text: request.text, providerID: descriptor.id)
        try Task.checkCancellation()

        // 2. Validate loopback endpoint at the transport boundary.
        let endpoint = endpointURL
        do {
            try LocalEndpointSecurity.validated(endpoint)
        } catch let violation as LocalEndpointSecurity.Violation {
            throw VoiceFailure(
                stage: .synthesis,
                code: .endpointUnreachable,
                providerID: descriptor.id,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .configureEndpoint,
                redactedDetail: "Local neural TTS refused invalid endpoint (\(violation))"
            )
        }

        let workTask = Task<SynthesizedAudio, Error> { [self] in
            try await performSynthesis(request: request, endpoint: endpoint)
        }
        registerTask(workTask, for: request.sessionID)
        defer { unregisterTask(for: request.sessionID) }

        return try await withTaskCancellationHandler {
            try await workTask.value
        } onCancel: {
            workTask.cancel()
        }
    }

    public func cancel(sessionID: VoiceSessionID) async {
        let task: Task<SynthesizedAudio, Error>? = {
            lock.lock()
            defer { lock.unlock() }
            return activeTasks.removeValue(forKey: sessionID)
        }()
        task?.cancel()
    }

    // MARK: - Internal synthesis execution

    private func performSynthesis(
        request: SynthesisRequest,
        endpoint: URL
    ) async throws -> SynthesizedAudio {
        let startTime = Date()
        try Task.checkCancellation()

        let remainingBudget = request.deadline.timeIntervalSince(startTime)
        guard remainingBudget > 0 else {
            throw VoiceFailure(
                stage: .synthesis,
                code: .requestTimeout,
                providerID: descriptor.id,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .configureEndpoint,
                redactedDetail: "Local neural TTS deadline expired before request"
            )
        }

        let effectiveBudget = min(synthesisTimeout, remainingBudget)

        var urlRequest = URLRequest(url: endpoint)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = effectiveBudget
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("audio/wav, audio/pcm, application/octet-stream", forHTTPHeaderField: "Accept")

        let payload = SpeechRequestBody(
            model: request.model,
            input: request.text,
            voice: request.voiceID,
            response_format: request.expectedFormat.requestFormatToken,
            speed: min(max(request.speed, 0.25), 4.0)
        )
        urlRequest.httpBody = try JSONEncoder().encode(payload)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await executeWithDeadline(
                request: urlRequest,
                maximumResponseBytes: maximumResponseBytes,
                budget: effectiveBudget
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let violation as LocalEndpointSecurity.Violation {
            throw mapSecurityViolation(violation)
        } catch let error as URLError where error.code == .timedOut {
            throw VoiceFailure(
                stage: .synthesis,
                code: .requestTimeout,
                providerID: descriptor.id,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .configureEndpoint,
                redactedDetail: "Local neural TTS synthesis timed out"
            )
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw VoiceFailure(
                stage: .synthesis,
                code: .endpointUnreachable,
                providerID: descriptor.id,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .configureEndpoint,
                redactedDetail: "Could not reach local neural TTS server"
            )
        }

        try Task.checkCancellation()

        guard let http = response as? HTTPURLResponse else {
            throw VoiceFailure(
                stage: .synthesis,
                code: .endpointUnreachable,
                providerID: descriptor.id,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .configureEndpoint,
                redactedDetail: "Local neural TTS returned a non-HTTP response"
            )
        }

        if (300...399).contains(http.statusCode) {
            throw VoiceFailure(
                stage: .synthesis,
                code: .endpointUnreachable,
                providerID: descriptor.id,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .configureEndpoint,
                redactedDetail: "Local neural TTS refused HTTP redirect (\(http.statusCode))"
            )
        }

        guard (200...299).contains(http.statusCode) else {
            throw VoiceFailure(
                stage: .synthesis,
                code: .endpointUnreachable,
                providerID: descriptor.id,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .configureEndpoint,
                redactedDetail: "Local neural TTS returned HTTP \(http.statusCode)"
            )
        }

        guard data.count <= maximumResponseBytes else {
            throw VoiceFailure(
                stage: .synthesis,
                code: .audioEncodingFailed,
                providerID: descriptor.id,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .configureEndpoint,
                redactedDetail: "Local neural TTS response exceeded byte ceiling"
            )
        }

        let validated: SynthesisAudioValidator.ValidatedLayout
        do {
            validated = try SynthesisAudioValidator.validate(
                data: data,
                format: request.expectedFormat,
                maximumBytes: maximumResponseBytes
            )
        } catch {
            throw VoiceFailure(
                stage: .synthesis,
                code: .audioEncodingFailed,
                providerID: descriptor.id,
                retryClass: .afterUserAction,
                artifactState: .absent,
                userAction: .configureEndpoint,
                redactedDetail: "Local neural TTS returned invalid audio payload"
            )
        }

        let latencyMs = Date().timeIntervalSince(startTime) * 1_000
        return SynthesizedAudio(
            data: data,
            format: request.expectedFormat,
            sampleRate: validated.sampleRate,
            channelCount: validated.channelCount,
            bitsPerSample: validated.bitsPerSample,
            isFloatPCM: validated.isFloatPCM,
            pcmDataRange: validated.pcmDataRange,
            frameCount: validated.frameCount,
            providerID: descriptor.id,
            modelVersion: request.model,
            voiceID: request.voiceID,
            latencyMs: latencyMs
        )
    }

    private struct LocalDeadlineExceededError: Error {}

    private func executeWithDeadline(
        request: URLRequest,
        maximumResponseBytes: Int,
        budget: TimeInterval
    ) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        guard budget > 0 else {
            throw URLError(.timedOut)
        }

        let transport = self.transport
        let sleepNanos = Self.sleepNanoseconds(for: budget)

        do {
            return try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
                group.addTask {
                    try await transport(request, maximumResponseBytes)
                }
                group.addTask {
                    try await Task.sleep(nanoseconds: sleepNanos)
                    try Task.checkCancellation()
                    throw LocalDeadlineExceededError()
                }

                guard let result = try await group.next() else {
                    throw CancellationError()
                }
                group.cancelAll()
                return result
            }
        } catch is LocalDeadlineExceededError {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw URLError(.timedOut)
        } catch {
            if Task.isCancelled {
                throw CancellationError()
            }
            throw error
        }
    }

    private static func sleepNanoseconds(for interval: TimeInterval) -> UInt64 {
        guard interval.isFinite, interval > 0 else { return 0 }
        let scaled = interval * 1_000_000_000
        let cap: Double = 1_000_000_000_000_000_000
        if scaled >= cap {
            return 1_000_000_000_000_000_000
        }
        return max(1, UInt64(scaled))
    }

    private func mapSecurityViolation(_ violation: LocalEndpointSecurity.Violation) -> VoiceFailure {
        let code: FailureCode = violation == .responseTooLarge ? .audioEncodingFailed : .endpointUnreachable
        return VoiceFailure(
            stage: .synthesis,
            code: code,
            providerID: descriptor.id,
            retryClass: .afterUserAction,
            artifactState: .absent,
            userAction: .configureEndpoint,
            redactedDetail: "LocalEndpointSecurity rejected synthesis request (\(violation))"
        )
    }

    private func registerTask(_ task: Task<SynthesizedAudio, Error>, for sessionID: VoiceSessionID) {
        lock.lock()
        activeTasks[sessionID] = task
        lock.unlock()
    }

    private func unregisterTask(for sessionID: VoiceSessionID) {
        lock.lock()
        activeTasks.removeValue(forKey: sessionID)
        lock.unlock()
    }

    private struct SpeechRequestBody: Encodable {
        let model: String
        let input: String
        let voice: String
        let response_format: String
        let speed: Double
    }

    static func parseVoiceCatalog(
        _ data: Data,
        providerID: String
    ) -> [SynthesisVoiceDescriptor] {
        struct VoicesObjectResponse: Decodable {
            struct VoiceItem: Decodable {
                let id: String?
                let name: String?
                let language: String?
            }

            let voices: [VoiceItem]?
        }
        struct VoicesStringArrayResponse: Decodable {
            let voices: [String]?
        }

        if let decoded = try? JSONDecoder().decode(VoicesStringArrayResponse.self, from: data),
           let voices = decoded.voices {
            return voices.compactMap { raw in
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return nil }
                return SynthesisVoiceDescriptor(
                    id: trimmed,
                    displayName: trimmed,
                    localeIdentifier: nil,
                    providerID: providerID
                )
            }
        }
        if let decoded = try? JSONDecoder().decode(VoicesObjectResponse.self, from: data),
           let voices = decoded.voices {
            return voices.compactMap { item in
                let id = (item.id ?? item.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !id.isEmpty else { return nil }
                let display = (item.name ?? id).trimmingCharacters(in: .whitespacesAndNewlines)
                return SynthesisVoiceDescriptor(
                    id: id,
                    displayName: display.isEmpty ? id : display,
                    localeIdentifier: item.language,
                    providerID: providerID
                )
            }
        }
        return []
    }
}
