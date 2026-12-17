import Darwin

/// Process resource readings for diagnostics and benchmarks.
public enum ProcessMetrics {
    /// The process's physical footprint in bytes (the value Activity Monitor
    /// reports as Memory), or nil if unavailable.
    public static func physicalFootprint() -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return info.phys_footprint
    }

    /// Formats a byte count as mebibytes with one decimal.
    public static func mebibytes(_ bytes: UInt64) -> String {
        let value = Double(bytes) / 1_048_576
        return "\((value * 10).rounded() / 10) MiB"
    }
}
