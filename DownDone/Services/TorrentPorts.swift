import Darwin
import Foundation

/// Выделяет свободные TCP/UDP-порты на всех интерфейсах. Порт освобождается
/// сразу после проверки; aria2 запускается следом. Небольшая гонка возможна,
/// но при занятом порте aria2 завершится с понятной ошибкой, а не откроет
/// чужой сокет.
enum TorrentPortAllocator {
    static func allocateTCP() -> UInt16? {
        allocate(socketType: SOCK_STREAM)
    }

    static func allocateUDP() -> UInt16? {
        allocate(socketType: SOCK_DGRAM)
    }

    private static func allocate(socketType: Int32) -> UInt16? {
        let descriptor = socket(AF_INET, socketType, 0)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: INADDR_ANY)

        var reuse: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        let bindResult = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(descriptor, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { return nil }

        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                getsockname(descriptor, sockaddrPointer, &length)
            }
        }
        guard nameResult == 0 else { return nil }
        return UInt16(bigEndian: address.sin_port)
    }
}
