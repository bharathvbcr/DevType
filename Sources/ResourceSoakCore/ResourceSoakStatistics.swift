import Darwin
import ExpanderEngine
import Foundation

/// Pure statistical calculations and `proc_pid_rusage` child-process sampling for the soak harness.
public enum ResourceSoakStatistics {
    /// Computes ordinary least squares (OLS) linear regression slope of `hostPhysFootprintBytes`
    /// over elapsed time in **bytes per minute**.
    ///
    /// When 4 or more samples are present, the first sample is skipped as a cold warm-up point
    /// so initial one-time allocations do not masquerade as a sustained memory leak.
    public static func memoryGrowthSlopeBytesPerMinute(samples: [ResourceSoakSample]) -> Double {
        guard samples.count >= 2 else { return 0.0 }
        let series: ArraySlice<ResourceSoakSample> = samples.count >= 4
            ? samples.dropFirst()
            : samples[...]
        let n = Double(series.count)
        guard n >= 2.0 else { return 0.0 }

        var sumX = 0.0
        var sumY = 0.0
        for sample in series {
            sumX += sample.elapsedSeconds / 60.0
            sumY += Double(sample.hostPhysFootprintBytes)
        }
        let meanX = sumX / n
        let meanY = sumY / n

        var numerator = 0.0
        var denominator = 0.0
        for sample in series {
            let dx = (sample.elapsedSeconds / 60.0) - meanX
            let dy = Double(sample.hostPhysFootprintBytes) - meanY
            numerator += dx * dy
            denominator += dx * dx
        }
        guard denominator > 0.0 else { return 0.0 }
        return roundToTwoDecimals(numerator / denominator)
    }

    /// Computes steady-state CPU usage percentage from cumulative Mach thread user+system time
    /// across the idle window: `((deltaUser + deltaSystem) / deltaWall) * 100`.
    public static func steadyStateCPUPercent(samples: [ResourceSoakSample]) -> Double {
        guard let first = samples.first, let last = samples.last else { return 0.0 }
        let elapsed = last.elapsedSeconds - first.elapsedSeconds
        guard elapsed > 0.0 else { return 0.0 }
        let startCPU = first.hostCPUUserSeconds + first.hostCPUSystemSeconds
        let endCPU = last.hostCPUUserSeconds + last.hostCPUSystemSeconds
        let deltaCPU = max(0.0, endCPU - startCPU)
        return roundToTwoDecimals((deltaCPU / elapsed) * 100.0)
    }

    /// Builds an `IdleStageSummary` from collected `.idle` stage samples.
    public static func summarizeIdle(samples: [ResourceSoakSample]) -> IdleStageSummary {
        guard let first = samples.first, let last = samples.last else {
            return IdleStageSummary(
                sampleCount: 0,
                durationSeconds: 0.0,
                steadyStateCPUPercent: 0.0,
                meanInstantCPUPercent: 0.0,
                initialPhysFootprintBytes: 0,
                finalPhysFootprintBytes: 0,
                peakPhysFootprintBytes: 0,
                meanPhysFootprintBytes: 0,
                memoryGrowthSlopeBytesPerMin: 0.0
            )
        }

        let duration = max(0.0, last.elapsedSeconds - first.elapsedSeconds)
        var peakFootprint: UInt64 = 0
        var footprintSum: Double = 0.0
        var instantCPUSum: Double = 0.0

        for sample in samples {
            if sample.hostPhysFootprintBytes > peakFootprint {
                peakFootprint = sample.hostPhysFootprintBytes
            }
            footprintSum += Double(sample.hostPhysFootprintBytes)
            instantCPUSum += sample.hostCPUUsagePercent
        }

        let count = Double(samples.count)
        return IdleStageSummary(
            sampleCount: samples.count,
            durationSeconds: roundToTwoDecimals(duration),
            steadyStateCPUPercent: steadyStateCPUPercent(samples: samples),
            meanInstantCPUPercent: roundToTwoDecimals(instantCPUSum / count),
            initialPhysFootprintBytes: first.hostPhysFootprintBytes,
            finalPhysFootprintBytes: last.hostPhysFootprintBytes,
            peakPhysFootprintBytes: peakFootprint,
            meanPhysFootprintBytes: UInt64((footprintSum / count).rounded()),
            memoryGrowthSlopeBytesPerMin: memoryGrowthSlopeBytesPerMinute(samples: samples)
        )
    }

    /// Builds an `ExpansionBurstSummary` from pre-burst, peak, and post-settle footprint readings.
    public static func summarizeExpansionBurst(
        iterations: Int,
        matchedCount: Int,
        durationSeconds: Double,
        preBurstPhysFootprintBytes: UInt64,
        peakPhysFootprintBytes: UInt64,
        postSettlePhysFootprintBytes: UInt64
    ) -> ExpansionBurstSummary {
        let retainedDelta = Int64(bitPattern: postSettlePhysFootprintBytes)
            &- Int64(bitPattern: preBurstPhysFootprintBytes)
        return ExpansionBurstSummary(
            iterations: iterations,
            matchedCount: matchedCount,
            durationSeconds: roundToTwoDecimals(max(0.0, durationSeconds)),
            preBurstPhysFootprintBytes: preBurstPhysFootprintBytes,
            peakPhysFootprintBytes: max(peakPhysFootprintBytes, preBurstPhysFootprintBytes),
            postSettlePhysFootprintBytes: postSettlePhysFootprintBytes,
            postBurstRetainedDeltaBytes: retainedDelta
        )
    }

    /// Captures a single `ResourceSoakSample` combining `ProcessResourceSnapshot.capture()` and
    /// optional child-process `proc_pid_rusage` measurements.
    public static func captureSample(
        elapsedSeconds: Double,
        stage: ResourceSoakStage,
        governor: ResourceGovernor = .shared,
        childPID: pid_t? = nil
    ) -> ResourceSoakSample {
        let snapshot = ProcessResourceSnapshot.capture(governor: governor)
        let childUsage = childPID.flatMap { ChildProcessUsageSampler.sample(pid: $0) }
        return ResourceSoakSample(
            elapsedSeconds: roundToTwoDecimals(max(0.0, elapsedSeconds)),
            stage: stage,
            hostPhysFootprintBytes: snapshot.memory?.physFootprintBytes ?? 0,
            hostResidentBytes: snapshot.memory?.residentBytes ?? 0,
            hostPeakResidentBytes: snapshot.memory?.peakResidentBytes ?? 0,
            hostCompressedBytes: snapshot.memory?.compressedBytes ?? 0,
            hostCPUUserSeconds: snapshot.cpu?.totalUserSeconds ?? 0.0,
            hostCPUSystemSeconds: snapshot.cpu?.totalSystemSeconds ?? 0.0,
            hostCPUUsagePercent: roundToTwoDecimals(snapshot.cpu?.aggregateCPUUsagePercent ?? 0.0),
            hostThreadCount: snapshot.cpu?.threadCount ?? 0,
            childActive: childUsage != nil,
            childPhysFootprintBytes: childUsage?.physFootprintBytes,
            childResidentBytes: childUsage?.residentBytes,
            governorEvictions: snapshot.governor.totalEvictions
        )
    }

    public static func roundToTwoDecimals(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return (value * 100.0).rounded() / 100.0
    }
}

/// Reads child-process physical footprint and resident memory via `proc_pid_rusage(RUSAGE_INFO_V4)`.
public enum ChildProcessUsageSampler {
    public static func sample(pid: pid_t) -> ChildProcessMemoryUsage? {
        guard pid > 0 else { return nil }
        var info = rusage_info_v4()
        let status: Int32 = withUnsafeMutablePointer(to: &info) { infoPointer in
            infoPointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { rusagePointer in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, rusagePointer)
            }
        }
        guard status == 0 else { return nil }
        return ChildProcessMemoryUsage(
            physFootprintBytes: info.ri_phys_footprint,
            residentBytes: info.ri_resident_size
        )
    }
}
