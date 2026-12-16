import ExpanderEngine
import Foundation

#if canImport(FoundationModels)
import FoundationModels
#endif

/// Structured judge verdict on a 1–5 scale for subjective writing transforms.
public struct JudgeVerdict: Codable, Equatable, Sendable {
    public let promptVersion: String
    public let tone: Int
    public let faithfulness: Int
    public let conciseness: Int
    public let rationale: String
    public let passed: Bool

    public init(
        promptVersion: String = JudgePrompt.version,
        tone: Int,
        faithfulness: Int,
        conciseness: Int,
        rationale: String,
        passed: Bool
    ) {
        self.promptVersion = promptVersion
        self.tone = tone
        self.faithfulness = faithfulness
        self.conciseness = conciseness
        self.rationale = rationale
        self.passed = passed
    }

    public static func evaluate(
        promptVersion: String = JudgePrompt.version,
        tone: Int,
        faithfulness: Int,
        conciseness: Int,
        rationale: String,
        criteria: JudgeExpectations
    ) -> JudgeVerdict {
        let clampedTone = max(1, min(5, tone))
        let clampedFaithfulness = max(1, min(5, faithfulness))
        let clampedConciseness = max(1, min(5, conciseness))
        let ok = Double(clampedTone) >= criteria.minTone
            && Double(clampedFaithfulness) >= criteria.minFaithfulness
            && Double(clampedConciseness) >= criteria.minConciseness
        return JudgeVerdict(
            promptVersion: promptVersion,
            tone: clampedTone,
            faithfulness: clampedFaithfulness,
            conciseness: clampedConciseness,
            rationale: rationale.trimmingCharacters(in: .whitespacesAndNewlines),
            passed: ok
        )
    }
}

/// Versioned judge prompt templates for subjective writing transforms.
public enum JudgePrompt {
    public static let version = "1.0.0"

    public static let systemInstructions = """
        You are a strict, deterministic writing-quality evaluator for DevType.
        Grade the candidate output for the requested transform on three integer axes from 1 to 5:
        - tone: 1 (wrong register/voice) to 5 (ideal tone for the requested transform).
        - faithfulness: 1 (hallucinates or drops key facts) to 5 (preserves all meaning and facts accurately).
        - conciseness: 1 (bloated, preamble, or filler) to 5 (tight, clean, and appropriately sized).
        Provide a brief one-sentence rationale. Be consistent and objective.
        """

    public static func userPrompt(
        kind: AITransformKind,
        input: String,
        output: String,
        criteria: JudgeExpectations,
        customInstructions: String? = nil
    ) -> String {
        var headerLines = [
            "Transform kind: \(kind.rawValue)"
        ]
        if let instructions = customInstructions.flatMap(AIActionSelection.normalized) {
            headerLines.append("Custom instructions: \(instructions)")
        }
        headerLines.append("Objective: \(criteria.objective)")
        let header = headerLines.joined(separator: "\n")
        return """
        \(header)

        Original input:
        \(input)

        Candidate output:
        \(output)

        Return integer scores (1-5) for tone, faithfulness, conciseness, and a one-sentence rationale.
        """
    }
}

/// Protocol abstracting subjective judge execution so `EvalRunner` is unit-testable without a live model.
public protocol AISubjectiveJudge: Sendable {
    func grade(
        kind: AITransformKind,
        input: String,
        output: String,
        criteria: JudgeExpectations,
        customInstructions: String?
    ) async -> Result<JudgeVerdict, AITransformError>
}

public extension AISubjectiveJudge {
    func grade(
        kind: AITransformKind,
        input: String,
        output: String,
        criteria: JudgeExpectations
    ) async -> Result<JudgeVerdict, AITransformError> {
        await grade(
            kind: kind,
            input: input,
            output: output,
            criteria: criteria,
            customInstructions: nil
        )
    }
}

/// Pure parsing and validation helpers for structured judge responses.
public enum JudgeGrader {
    private struct RawJudgePayload: Decodable {
        let tone: Int
        let faithfulness: Int
        let conciseness: Int
        let rationale: String
    }

    /// Returns whether a kind is eligible for judge-layer scoring.
    /// Strict objective formats (`toJson`, `toTable`, `proofread`, `gitCommitMessage`) are never judged.
    public static func shouldJudge(kind: AITransformKind, criteria: JudgeExpectations?) -> Bool {
        guard !EvalCorpus.strictObjectiveKinds.contains(kind) else { return false }
        guard EvalCorpus.subjectiveKinds.contains(kind) || kind == .custom else { return false }
        return criteria != nil
    }

    /// Parses a raw JSON verdict string (used in unit tests and fallback decoding).
    public static func parseVerdict(
        from jsonText: String,
        criteria: JudgeExpectations,
        promptVersion: String = JudgePrompt.version
    ) -> JudgeVerdict? {
        let trimmed = jsonText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = trimmed.data(using: .utf8),
              let raw = try? JSONDecoder().decode(RawJudgePayload.self, from: data) else {
            return nil
        }
        guard (1...5).contains(raw.tone),
              (1...5).contains(raw.faithfulness),
              (1...5).contains(raw.conciseness) else {
            return nil
        }
        return JudgeVerdict.evaluate(
            promptVersion: promptVersion,
            tone: raw.tone,
            faithfulness: raw.faithfulness,
            conciseness: raw.conciseness,
            rationale: raw.rationale,
            criteria: criteria
        )
    }

#if canImport(FoundationModels)
    @available(macOS 26.0, *)
    public static func verdictSchema() throws -> GenerationSchema {
        let scoreSchema = DynamicGenerationSchema(type: Int.self)
        let rationaleSchema = DynamicGenerationSchema(type: String.self)
        let root = DynamicGenerationSchema(
            name: "SubjectiveJudgeVerdict",
            description: "Deterministic 1-5 writing quality evaluation scores.",
            properties: [
                DynamicGenerationSchema.Property(
                    name: "tone",
                    description: "Integer score from 1 to 5 for register and tone appropriateness.",
                    schema: scoreSchema
                ),
                DynamicGenerationSchema.Property(
                    name: "faithfulness",
                    description: "Integer score from 1 to 5 for preserving meaning and facts without hallucination.",
                    schema: scoreSchema
                ),
                DynamicGenerationSchema.Property(
                    name: "conciseness",
                    description: "Integer score from 1 to 5 for tightness and absence of filler or preamble.",
                    schema: scoreSchema
                ),
                DynamicGenerationSchema.Property(
                    name: "rationale",
                    description: "One concise sentence explaining the scores.",
                    schema: rationaleSchema
                )
            ]
        )
        return try GenerationSchema(root: root, dependencies: [])
    }

    @available(macOS 26.0, *)
    public static func verdict(
        from content: GeneratedContent,
        criteria: JudgeExpectations
    ) -> JudgeVerdict? {
        guard let tone = try? content.value(Int.self, forProperty: "tone"),
              let faithfulness = try? content.value(Int.self, forProperty: "faithfulness"),
              let conciseness = try? content.value(Int.self, forProperty: "conciseness"),
              let rationale = try? content.value(String.self, forProperty: "rationale") else {
            return nil
        }
        return JudgeVerdict.evaluate(
            promptVersion: JudgePrompt.version,
            tone: tone,
            faithfulness: faithfulness,
            conciseness: conciseness,
            rationale: rationale,
            criteria: criteria
        )
    }
#endif
}

#if canImport(FoundationModels)
/// On-device deterministic judge backed by Apple Foundation Models (greedy sampling).
@available(macOS 26.0, *)
public actor OnDeviceJudge: AISubjectiveJudge {
    private let model: SystemLanguageModel

    public init() {
        self.model = SystemLanguageModel(
            useCase: .general,
            guardrails: .permissiveContentTransformations
        )
    }

    public func grade(
        kind: AITransformKind,
        input: String,
        output: String,
        criteria: JudgeExpectations,
        customInstructions: String? = nil
    ) async -> Result<JudgeVerdict, AITransformError> {
        guard JudgeGrader.shouldJudge(kind: kind, criteria: criteria) else {
            return .failure(.unsupportedGuide)
        }
        let schema: GenerationSchema
        do {
            schema = try JudgeGrader.verdictSchema()
        } catch {
            return .failure(.decodingFailure)
        }

        let session = LanguageModelSession(
            model: model,
            instructions: JudgePrompt.systemInstructions
        )
        let prompt = Prompt(JudgePrompt.userPrompt(
            kind: kind,
            input: input,
            output: output,
            criteria: criteria,
            customInstructions: customInstructions
        ))
        // Greedy sampling ensures deterministic judge scoring with zero temperature variance.
        let options = GenerationOptions(
            sampling: .greedy,
            maximumResponseTokens: 256
        )

        do {
            let response = try await session.respond(
                to: prompt,
                schema: schema,
                includeSchemaInPrompt: true,
                options: options
            )
            guard let verdict = JudgeGrader.verdict(from: response.content, criteria: criteria) else {
                return .failure(.decodingFailure)
            }
            return .success(verdict)
        } catch {
            if AITransformError.isSystemDeferral(error) {
                return .failure(.deferredBySystem)
            }
            if error is CancellationError {
                return .failure(.discarded)
            }
            return .failure(.unknown(error.localizedDescription))
        }
    }
}
#endif
