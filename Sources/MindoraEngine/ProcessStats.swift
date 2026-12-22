import Darwin

enum ProcessStats {
    /// A process's physical footprint in bytes: what Activity Monitor shows as "Memory".
    static func memoryFootprint(of pid: pid_t = getpid()) -> UInt64? {
        var usage = rusage_info_v4()
        let status = withUnsafeMutablePointer(to: &usage) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        return status == 0 ? usage.ri_phys_footprint : nil
    }
}
