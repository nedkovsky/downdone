import Foundation

/// Минимальное чтение control-файла aria2 для проверки, что незавершённая
/// сессия относится к тому же торренту. Формат: 8 байт заголовка,
/// 2 байта длины info hash (big-endian, ожидается 20), затем 20 байт hash.
enum TorrentControlFile {
    static let headerBytes = 10
    static let infoHashBytes = 20

    static func infoHash(at url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: headerBytes + infoHashBytes),
              data.count >= headerBytes + infoHashBytes else {
            return nil
        }
        let bytes = [UInt8](data)
        let length = (UInt16(bytes[8]) << 8) | UInt16(bytes[9])
        guard length == UInt16(infoHashBytes) else { return nil }
        let hash = bytes[headerBytes..<(headerBytes + infoHashBytes)]
        return hash.map { String(format: "%02x", $0) }.joined()
    }
}
