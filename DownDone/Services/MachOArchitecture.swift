import Darwin
import Foundation

/// Чтение архитектур исполняемых файлов Mach-O без внешних утилит и shell.
/// Используется DependencyManager для проверки совместимости встроенных
/// компонентов с текущим процессором.
enum MachOArchitecture {
    private static let fatMagic: UInt32 = 0xcafebabe          // big-endian
    private static let magic32LE: UInt32 = 0xfeedface        // thin, host LE
    private static let magic64LE: UInt32 = 0xfeedfacf        // thin, host LE

    // Полные значения cputype из mach-o/loader.h:
    // CPU_ARCH_ABI64 = 0x01000000, CPU_ARCH_ABI64_32 = 0x02000000.
    private static let cpuTypeX86: UInt32 = 0x00000007
    private static let cpuTypeX86_64: UInt32 = 0x01000007   // CPU_TYPE_X86 | ABI64
    private static let cpuTypeArm: UInt32 = 0x0000000C
    private static let cpuTypeArm64: UInt32 = 0x0100000C     // CPU_TYPE_ARM | ABI64 (arm64, subtype 2 — arm64e)
    private static let cpuTypeArm64_32: UInt32 = 0x0200000C

    /// Имена архитектур из заголовка файла: `["arm64"]`, `["x86_64", "arm64"]`.
    /// Пустой массив — если файл не является Mach-O или недоступен.
    static func architectures(ofFileAt url: URL) -> [String] {
        guard let data = try? Data(contentsOf: url, options: [.alwaysMapped]) else {
            return []
        }
        return architectures(of: data)
    }

    static func architectures(of data: Data) -> [String] {
        guard data.count >= 8 else { return [] }
        let bytes = [UInt8](data.prefix(64))

        // Fat-контейнер хранит поля big-endian.
        let magicBE = UInt32(bytes[0]) << 24 | UInt32(bytes[1]) << 16
            | UInt32(bytes[2]) << 8 | UInt32(bytes[3])
        if magicBE == fatMagic {
            return architecturesOfFat(bytes: bytes)
        }

        // Тонкие Mach-O на arm/x86 хранят поля little-endian.
        let magicLE = UInt32(bytes[3]) << 24 | UInt32(bytes[2]) << 16
            | UInt32(bytes[1]) << 8 | UInt32(bytes[0])
        guard magicLE == magic64LE || magicLE == magic32LE else { return [] }

        let cpuTypeLE = UInt32(bytes[7]) << 24 | UInt32(bytes[6]) << 16
            | UInt32(bytes[5]) << 8 | UInt32(bytes[4])
        if let name = architectureName(cpuType: cpuTypeLE) {
            return [name]
        }
        return []
    }
    private static func architecturesOfFat(bytes: [UInt8]) -> [String] {
        func be32(_ index: Int) -> UInt32 {
            UInt32(bytes[index]) << 24 | UInt32(bytes[index + 1]) << 16
                | UInt32(bytes[index + 2]) << 8 | UInt32(bytes[index + 3])
        }

        let count = be32(4)
        guard count > 0, count <= 16, bytes.count >= 8 + Int(count) * 20 else { return [] }

        var names: [String] = []
        for index in 0..<Int(count) {
            let entryOffset = 8 + index * 20
            let cpuType = be32(entryOffset)
            if let name = architectureName(cpuType: cpuType), !names.contains(name) {
                names.append(name)
            }
        }
        return names
    }

    private static func architectureName(cpuType: UInt32) -> String? {
        switch cpuType {
        case cpuTypeArm64: return "arm64"
        case cpuTypeArm64_32: return "arm64_32"
        case cpuTypeX86_64: return "x86_64"
        case cpuTypeX86: return "i386"
        case cpuTypeArm: return "arm"
        default: return nil
        }
    }

    /// Архитектура текущего процесса: "arm64" или "x86_64".
    static var hostArchitecture: String {
        var buffer = [CChar](repeating: 0, count: 64)
        var size = buffer.count - 1
        let result = sysctlbyname("hw.machine", &buffer, &size, nil, 0)
        guard result == 0,
              let value = String(cString: buffer, encoding: .utf8),
              !value.isEmpty else {
            return ""
        }
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasPrefix("arm64") { return "arm64" }
        if normalized.hasPrefix("x86_64") || normalized.hasPrefix("amd64") { return "x86_64" }
        return normalized
    }

    /// Текущий процессор — Intel (x86_64 без Rosetta-трансляции Apple Silicon
    /// тоже сообщает x86_64, поэтому проверяем только строку архитектуры).
    static var isIntel: Bool { hostArchitecture == "x86_64" }

    /// Совместимы ли архитектуры файла с текущим процессором.
    /// На Apple Silicon допускается x86_64 через Rosetta.
    static func isCompatible(withHost architectures: [String]) -> Bool {
        let host = hostArchitecture
        guard !host.isEmpty else { return !architectures.isEmpty }
        let mapped = architectures.map { $0.lowercased() }
        if mapped.contains(host) { return true }
        if host == "arm64" { return mapped.contains("x86_64") }
        return false
    }
}
