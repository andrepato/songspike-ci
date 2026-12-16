import Darwin
import Foundation

/// Memory readouts for the live progress display and the run log.
///
/// Two numbers matter for the spike:
/// - `phys_footprint` (task_vm_info): what jetsam actually charges the
///   app. Its peak across a generation is the measurement that decides
///   whether a tier survives on an 8 GB device.
/// - `os_proc_available_memory()`: headroom left before jetsam kills us.
enum MemorySampler {

    /// Current physical footprint in bytes, or nil if task_info fails.
    static func footprintBytes() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size
        )
        let kr = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        return info.phys_footprint
    }

    /// Bytes still available to this process before the jetsam limit.
    static func availableBytes() -> UInt64 {
        let available = os_proc_available_memory()
        return available > 0 ? UInt64(available) : 0
    }

    /// Build 29: the kernel's own lifetime peak footprint for this
    /// process — `ri_lifetime_max_phys_footprint` from
    /// `rusage_info_v4`, the high-water mark the jetsam ledger
    /// itself keeps. This is the number the Build 27 reviewers
    /// (Claude + Codex) pointed at: the app's 250 ms sampler
    /// structurally cannot see a sub-sample killing peak (the
    /// Build 27 prefill death persisted no sample above 1,920 MB
    /// against a ≈2,458 MB limit), while the kernel's peak is
    /// exact by construction. Read at snapshot writes and at run
    /// end; on a killed run the LAST snapshot's value is the
    /// closest-to-death exact peak the record can carry. Falls
    /// back to the current footprint when the rusage call fails.
    static func kernelPeakFootprintBytes() -> UInt64? {
        var info = rusage_info_v4()
        let kr = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t.self, capacity: 1) {
                proc_pid_rusage(getpid(), RUSAGE_INFO_V4, $0)
            }
        }
        guard kr == 0 else { return footprintBytes() }
        return info.ri_lifetime_max_phys_footprint
    }

    static func megabytes(_ bytes: UInt64) -> Double {
        Double(bytes) / 1_000_000
    }
}

/// Static device facts written into every run-log row.
enum DeviceInfo {

    /// Hardware identifier, e.g. "iPad14,4" (André's M2 iPad Pro 11").
    static var modelIdentifier: String {
        var systemInfo = utsname()
        uname(&systemInfo)
        let mirror = Mirror(reflecting: systemInfo.machine)
        let identifier = mirror.children.reduce(into: "") { partial, child in
            guard let value = child.value as? Int8, value != 0 else { return }
            partial.append(Character(UnicodeScalar(UInt8(value))))
        }
        return identifier.isEmpty ? "unknown" : identifier
    }

    static var osVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    static func thermalStateName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }
}
