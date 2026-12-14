import Darwin
import Foundation

/// Captures a point-in-time, privacy-safe resource snapshot of the current process using Mach
/// `task_vm_info` and `thread_basic_info` APIs, paired with `ResourceGovernor` cache/subprocess
/// counters.
///
/// **Privacy:** emits only numeric Mach counters, timer cadence constants, and bounded/sanitized
/// subsystem names with finite state labels. Never emits user text, snippet bodies, or paths.
public enum ProcessResourceSnapshot {
    public struct MemorySnapshot: Equatable, Sendable {
        public let physFootprintBytes: UInt64
        public let residentBytes: UInt64
        public let peakResidentBytes: UInt64
        public let compressedBytes: UInt64

        public init(
            physFootprintBytes: UInt64,
            residentBytes: UInt64,
            peakResidentBytes: UInt64,
            compressedBytes: UInt64
        ) {
            self.physFootprintBytes = physFootprintBytes
            self.residentBytes = residentBytes
            self.peakResidentBytes = peakResidentBytes
            self.compressedBytes = compressedBytes
        }
    }

    public struct CPUSnapshot: Equatable, Sendable {
        public let threadCount: Int
        public let totalUserSeconds: Double
        public let totalSystemSeconds: Double
        public let aggregateCPUUsagePercent: Double

        public init(
            threadCount: Int,
            totalUserSeconds: Double,
            totalSystemSeconds: Double,
            aggregateCPUUsagePercent: Double
        ) {
            self.threadCount = max(0, threadCount)
            self.totalUserSeconds = max(0, totalUserSeconds)
            self.totalSystemSeconds = max(0, totalSystemSeconds)
            self.aggregateCPUUsagePercent = max(0, aggregateCPUUsagePercent)
        }
    }

    public struct Summary: Equatable, Sendable {
        public let memory: MemorySnapshot?
        public let cpu: CPUSnapshot?
        public let governor: ResourceGovernor.DiagnosticsSnapshot
        public let timerCadences: [String]

        public init(
            memory: MemorySnapshot?,
            cpu: CPUSnapshot?,
            governor: ResourceGovernor.DiagnosticsSnapshot,
            timerCadences: [String] = ProcessResourceSnapshot.defaultTimerCadences
        ) {
            self.memory = memory
            self.cpu = cpu
            self.governor = governor
            self.timerCadences = timerCadences
        }

        /// Formats the snapshot into privacy-safe, content-free lines suitable for
        /// `DiagnosticReport`.
        public func diagnosticLines() -> [String] {
            var lines: [String] = []
            if let memory {
                lines.append(
                    "Memory (Mach task_vm_info): phys_footprint=\(ProcessResourceSnapshot.formatMiB(memory.physFootprintBytes)) "
                        + "(\(memory.physFootprintBytes) B); "
                        + "resident=\(ProcessResourceSnapshot.formatMiB(memory.residentBytes)); "
                        + "peak_resident=\(ProcessResourceSnapshot.formatMiB(memory.peakResidentBytes)); "
                        + "compressed=\(ProcessResourceSnapshot.formatMiB(memory.compressedBytes))"
                )
            } else {
                lines.append("Memory (Mach task_vm_info): unavailable")
            }

            if let cpu {
                let userFormatted = String(format: "%.3f", cpu.totalUserSeconds)
                let systemFormatted = String(format: "%.3f", cpu.totalSystemSeconds)
                let usageFormatted = String(format: "%.1f", cpu.aggregateCPUUsagePercent)
                lines.append(
                    "CPU (Mach threads): threads=\(cpu.threadCount); "
                        + "user=\(userFormatted)s; system=\(systemFormatted)s; "
                        + "instant_usage=\(usageFormatted)%"
                )
            } else {
                lines.append("CPU (Mach threads): unavailable")
            }

            let cadenceSummary = timerCadences.map {
                ProcessResourceSnapshot.sanitizeToken($0, label: "timerCadence", domain: "resource-timer-cadence")
            }.joined(separator: ", ")
            lines.append("Background timer cadences: \(cadenceSummary.isEmpty ? "(none)" : cadenceSummary)")

            let iso = ISO8601DateFormatter()
            iso.formatOptions = [.withInternetDateTime]
            let lastEviction = governor.lastEvictionAt.map { iso.string(from: $0) } ?? "never"
            lines.append(
                "ResourceGovernor: monitoring=\(governor.isMonitoring ? "active" : "stopped"); "
                    + "last_pressure=\(governor.lastPressureLevel.rawValue); "
                    + "warnings=\(governor.warningEventCount); "
                    + "criticals=\(governor.criticalEventCount); "
                    + "evictions=\(governor.totalEvictions); "
                    + "reclaimed_est=\(ProcessResourceSnapshot.formatMiB(UInt64(max(0, governor.totalReclaimedBytesEstimate)))); "
                    + "last_eviction=\(lastEviction)"
            )

            if governor.participants.isEmpty {
                lines.append("Registered participants: (none)")
            } else {
                for participant in governor.participants {
                    let safeName = ProcessResourceSnapshot.sanitizeToken(
                        participant.name,
                        label: "participant",
                        domain: "resource-participant-name"
                    )
                    let safeState = ProcessResourceSnapshot.sanitizeToken(
                        participant.state,
                        label: "state",
                        domain: "resource-participant-state"
                    )
                    lines.append(
                        "  participant \(safeName): items=\(participant.itemCount); "
                            + "est_bytes=\(participant.estimatedBytes); "
                            + "state=\(safeState)"
                    )
                }
            }
            return lines
        }
    }

    /// Documented background timer cadences active during normal app execution.
    public static let defaultTimerCadences: [String] = [
        "SecureInputMonitor=350ms",
        "EventTapHealth=2s",
        "PermissionObserver=2s/30s",
        "DevLogMirror=60s",
        "ResourceGovernor=event-driven"
    ]

    /// Captures live Mach memory, thread CPU, and `ResourceGovernor` state.
    public static func capture(governor: ResourceGovernor = .shared) -> Summary {
        Summary(
            memory: captureMemory(),
            cpu: captureCPU(),
            governor: governor.diagnosticsSnapshot()
        )
    }

    /// Reads `task_vm_info_data_t` for the current task.
    public static func captureMemory() -> MemorySnapshot? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size
        )
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return MemorySnapshot(
            physFootprintBytes: info.phys_footprint,
            residentBytes: info.resident_size,
            peakResidentBytes: info.resident_size_peak,
            compressedBytes: info.compressed
        )
    }

    /// Reads `thread_basic_info_data_t` across all threads of the current task.
    public static func captureCPU() -> CPUSnapshot? {
        var threadList: thread_act_array_t?
        var threadCount: mach_msg_type_number_t = 0
        let kr = task_threads(mach_task_self_, &threadList, &threadCount)
        guard kr == KERN_SUCCESS, let threads = threadList else { return nil }

        let count = Int(threadCount)
        defer {
            for index in 0..<count {
                mach_port_deallocate(mach_task_self_, threads[index])
            }
            let allocationSize = vm_size_t(count * MemoryLayout<thread_t>.stride)
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: threads), allocationSize)
        }

        var totalUserSeconds = 0.0
        var totalSystemSeconds = 0.0
        var aggregateUsagePercent = 0.0

        for index in 0..<count {
            var threadInfo = thread_basic_info_data_t()
            var infoCount = mach_msg_type_number_t(
                MemoryLayout<thread_basic_info_data_t>.size / MemoryLayout<natural_t>.size
            )
            let infoResult: kern_return_t = withUnsafeMutablePointer(to: &threadInfo) { infoPtr in
                infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(infoCount)) { intPtr in
                    thread_info(threads[index], thread_flavor_t(THREAD_BASIC_INFO), intPtr, &infoCount)
                }
            }
            guard infoResult == KERN_SUCCESS else { continue }

            totalUserSeconds += Double(threadInfo.user_time.seconds)
                + Double(threadInfo.user_time.microseconds) / 1_000_000.0
            totalSystemSeconds += Double(threadInfo.system_time.seconds)
                + Double(threadInfo.system_time.microseconds) / 1_000_000.0

            if (threadInfo.flags & TH_FLAGS_IDLE) == 0 {
                aggregateUsagePercent += Double(threadInfo.cpu_usage) / Double(TH_USAGE_SCALE) * 100.0
            }
        }

        return CPUSnapshot(
            threadCount: count,
            totalUserSeconds: totalUserSeconds,
            totalSystemSeconds: totalSystemSeconds,
            aggregateCPUUsagePercent: aggregateUsagePercent
        )
    }

    static func formatMiB(_ bytes: UInt64) -> String {
        let mib = Double(bytes) / 1_048_576.0
        return String(format: "%.2f MiB", mib)
    }

    /// Redacts any string that looks like a filesystem path or exceeds strict token bounds so
    /// resource summaries can never leak paths or user text.
    static func sanitizeToken(_ raw: String, label: String, domain: String) -> String {
        if raw.contains("/Users/") || raw.contains("/Volumes/") || raw.contains("/private/")
            || raw.contains("/var/") || raw.contains("/tmp/") || raw.hasPrefix("/") || raw.contains("~") {
            return DiagnosticPrivacy.textShape(raw, label: label, domain: domain)
        }
        return DiagnosticPrivacy.boundedIdentifier(raw, label: label, domain: domain, maxUTF8Bytes: 128)
    }
}
