import Foundation

/// One scheduled trial in an interleaved ABBA sequence.
public struct ABBATrial: Equatable, Sendable {
    public let surface: BenchmarkSurfaceID
    public let round: Int
    public let slotInRound: Int
    public let arm: BenchmarkArm
    public let isWarmup: Bool

    public init(
        surface: BenchmarkSurfaceID,
        round: Int,
        slotInRound: Int,
        arm: BenchmarkArm,
        isWarmup: Bool
    ) {
        self.surface = surface
        self.round = round
        self.slotInRound = slotInRound
        self.arm = arm
        self.isWarmup = isWarmup
    }
}

/// Deterministic interleaved ABBA trial planner.
///
/// Each round executes `[DevType, macOS, macOS, DevType]` (or flipped on odd rounds
/// `[macOS, DevType, DevType, macOS]`) so thermal throttling, background daemons, and
/// cache warming affect both arms symmetrically.
public enum ABBAPlanner {
    public static func schedule(
        surfaces: [BenchmarkSurfaceID],
        warmupRounds: Int,
        measuredRounds: Int
    ) -> [ABBATrial] {
        precondition(warmupRounds >= 0, "warmupRounds must be non-negative")
        precondition(measuredRounds > 0, "measuredRounds must be positive")

        var trials: [ABBATrial] = []
        let totalRounds = warmupRounds + measuredRounds

        for surface in surfaces {
            for roundIndex in 0..<totalRounds {
                let isWarmup = roundIndex < warmupRounds
                let pattern: [BenchmarkArm] = roundIndex.isMultiple(of: 2)
                    ? [.devType, .macOSBaseline, .macOSBaseline, .devType]
                    : [.macOSBaseline, .devType, .devType, .macOSBaseline]

                for (slot, arm) in pattern.enumerated() {
                    trials.append(ABBATrial(
                        surface: surface,
                        round: roundIndex,
                        slotInRound: slot,
                        arm: arm,
                        isWarmup: isWarmup
                    ))
                }
            }
        }
        return trials
    }
}
