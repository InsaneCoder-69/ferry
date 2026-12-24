import Foundation
import Darwin

/// Zero-overhead-when-idle RAM & memory footprint snapshot for diagnostics (`memstats` test hook / logs).
/// Reads kernel accounting on demand via `task_info(TASK_VM_INFO)` and `mach_task_basic_info`.
public struct MemSnapshot: Equatable, Sendable {
    public let physFootprintBytes: UInt64
    public let residentBytes: UInt64

    public var physFootprintMB: Double { Double(physFootprintBytes) / (1024 * 1024) }
    public var residentMB: Double { Double(residentBytes) / (1024 * 1024) }

    public var summary: String {
        String(format: "memstats: foot=%.1f MB rss=%.1f MB", physFootprintMB, residentMB)
    }

    public static func current() -> MemSnapshot {
        var vm = task_vm_info_data_t()
        var vmCount = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let vmRes = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(vmCount)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &vmCount)
            }
        }
        let foot: UInt64 = vmRes == KERN_SUCCESS ? vm.phys_footprint : 0

        var basic = mach_task_basic_info()
        var basicCount = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let bRes = withUnsafeMutablePointer(to: &basic) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &basicCount)
            }
        }
        let rss: UInt64 = bRes == KERN_SUCCESS ? basic.resident_size : 0
        return MemSnapshot(physFootprintBytes: foot, residentBytes: rss)
    }
}
