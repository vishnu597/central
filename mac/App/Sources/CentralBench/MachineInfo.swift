import Darwin
import Foundation

struct MachineInfo {
    var model: String
    var chip: String
    var memory: String
    var os: String

    static func current() -> MachineInfo {
        let bytes = Double(sysctlInt("hw.memsize") ?? 0)
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return MachineInfo(
            model: sysctlString("hw.model") ?? "unknown",
            chip: sysctlString("machdep.cpu.brand_string") ?? "unknown",
            memory: String(format: "%.0f GB RAM", bytes / 1_073_741_824),
            os: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")
    }

    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    static func sysctlInt(_ name: String) -> Int64? {
        var value: Int64 = 0
        var size = MemoryLayout<Int64>.size
        return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : nil
    }
}
