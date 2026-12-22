import Foundation
import IOKit.ps
import MindoraCore

/// Reads this Mac's specs live (M3.4's model recommendation): memory, chip name, free space where
/// models go, and whether it's on battery. Nothing is hard-coded.
public enum MacSpecsReader {
    public static func read(modelsFolder: URL) -> MacSpecs {
        MacSpecs(memoryBytes: Int64(ProcessInfo.processInfo.physicalMemory), chip: chipName(), freeDiskBytes: freeSpace(near: modelsFolder),
                 onBattery: onBattery())
    }

    /// `machdep.cpu.brand_string`: "Apple M5 Pro".
    static func chipName() -> String? {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0) == 0 else { return nil }
        let name = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return name.isEmpty ? nil : name.trimmingCharacters(in: .whitespaces)
    }

    /// Free space for important files on the folder's volume (the folder, or its nearest existing parent).
    static func freeSpace(near folder: URL) -> Int64? {
        var url = folder
        while !FileManager.default.fileExists(atPath: url.path), url.pathComponents.count > 1 {
            url = url.deletingLastPathComponent()
        }
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage
    }

    /// nil on a Mac without a battery.
    public static func onBattery() -> Bool? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
            let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        else { return nil }
        let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] ?? []
        guard !sources.isEmpty else { return nil }
        return type == kIOPSBatteryPowerValue
    }
}
