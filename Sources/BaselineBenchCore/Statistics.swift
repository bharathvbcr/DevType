import Foundation

/// Pure statistical calculations for latency distributions, delivery rates, and ratios.
public enum BenchmarkStatistics {
    /// Linearly interpolated percentile in `[0, 1]` over sorted finite samples.
    public static func percentile(_ samples: [Double], q: Double) -> Double {
        let sorted = samples.filter(\.isFinite).sorted()
        guard !sorted.isEmpty else { return 0.0 }
        let clamped = min(max(q, 0.0), 1.0)
        if sorted.count == 1 { return sorted[0] }
        let position = clamped * Double(sorted.count - 1)
        let lower = Int(floor(position))
        let upper = Int(ceil(position))
        if lower == upper { return sorted[lower] }
        let weight = position - Double(lower)
        return sorted[lower] + (sorted[upper] - sorted[lower]) * weight
    }

    public static func distribution(from samples: [Double]) -> LatencyDistribution {
        let finite = samples.filter(\.isFinite)
        let roundedSamples = finite.map { roundToTenths($0) }
        guard !finite.isEmpty else {
            return LatencyDistribution(p50: 0, p95: 0, min: 0, max: 0, samples: [])
        }
        return LatencyDistribution(
            p50: roundToTenths(percentile(finite, q: 0.50)),
            p95: roundToTenths(percentile(finite, q: 0.95)),
            min: roundToTenths(finite.min() ?? 0),
            max: roundToTenths(finite.max() ?? 0),
            samples: roundedSamples
        )
    }

    public static func deliveryRate(delivered: Int, attempted: Int) -> Double {
        guard attempted > 0 else { return 0.0 }
        return roundToFourDecimals(Double(delivered) / Double(attempted))
    }

    /// Computes `devTypeP95 / max(baselineP95, 1.0)` so sub-millisecond baseline noise
    /// cannot explode the ratio. When the baseline never delivered on a surface (p95 == 0),
    /// returns 0.0 (meaning baseline failed to deliver rather than DevType regressing).
    public static func p95Ratio(devTypeP95: Double, baselineP95: Double) -> Double {
        guard baselineP95 > 0 else { return 0.0 }
        let denominator = max(baselineP95, 1.0)
        return roundToTwoDecimals(devTypeP95 / denominator)
    }

    public static func roundToTenths(_ value: Double) -> Double {
        (value * 10.0).rounded() / 10.0
    }

    public static func roundToTwoDecimals(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }

    public static func roundToFourDecimals(_ value: Double) -> Double {
        (value * 10_000.0).rounded() / 10_000.0
    }
}
