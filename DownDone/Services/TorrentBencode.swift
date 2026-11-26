import Foundation

enum TorrentParseError: LocalizedError, Equatable {
    case tooLarge
    case malformed(String)
    case missingField(String)
    case invalidField(String)
    case tooManyItems
    case tooDeep
    case unsafePath(String)
    case unsafeNetworkAddress(String)
    case noFiles
    case sizeOverflow
    case unsupported(String)

    var errorDescription: String? {
        switch self {
        case .tooLarge:
            L10n.t("The torrent file is too large.")
        case .malformed(let detail):
            L10n.f("Corrupted torrent metadata: %@.", detail)
        case .missingField(let field):
            L10n.f("The torrent is missing a required field \"%@\".", field)
        case .invalidField(let field):
            L10n.f("The torrent has an invalid field \"%@\".", field)
        case .tooManyItems:
            L10n.t("The torrent contains too many items.")
        case .tooDeep:
            L10n.t("Torrent metadata is nested too deeply.")
        case .unsafePath(let path):
            L10n.f("Unsafe path inside torrent: %@.", path)
        case .unsafeNetworkAddress(let address):
            L10n.f("The torrent references a local or reserved address: %@.", address)
        case .noFiles:
            L10n.t("The torrent contains no files.")
        case .sizeOverflow:
            L10n.t("Total size of torrent files exceeds the allowed limit.")
        case .unsupported(let detail):
            L10n.f("Unsupported torrent: %@.", detail)
        }
    }
}

/// Минимальный bencode-декодер с ограничениями по размеру, глубине и
/// количеству элементов. Хранит диапазон байтов info-словаря для SHA-1.
enum BencodeValue: Equatable, Sendable {
    case integer(Int64)
    case bytes(Data)
    case list([BencodeValue])
    case dictionary([String: BencodeValue])

    var stringValue: String? {
        guard case .bytes(let data) = self else { return nil }
        return String(data: data, encoding: .utf8)
    }

    var integerValue: Int64? {
        guard case .integer(let value) = self else { return nil }
        return value
    }

    var listValue: [BencodeValue]? {
        guard case .list(let value) = self else { return nil }
        return value
    }

    var dictionaryValue: [String: BencodeValue]? {
        guard case .dictionary(let value) = self else { return nil }
        return value
    }

    subscript(key: String) -> BencodeValue? {
        dictionaryValue?[key]
    }
}

struct ParsedBencode: Sendable {
    let value: BencodeValue
    let infoRange: Range<Int>?
    let infoBytes: Data?

    var infoDictionary: [String: BencodeValue]? {
        value["info"]?.dictionaryValue
    }
}

struct BencodeParser {
    static let maxBytes = 16 * 1024 * 1024
    static let maxDepth = 32
    static let maxItems = 200_000

    private let bytes: [UInt8]
    private var index = 0
    private var items = 0

    init(data: Data) throws {
        guard data.count <= Self.maxBytes else { throw TorrentParseError.tooLarge }
        self.bytes = Array(data)
    }

    static func parse(_ data: Data) throws -> ParsedBencode {
        var parser = try BencodeParser(data: data)
        let (value, start, end) = try parser.parseValue(depth: 0)
        guard end == parser.bytes.count else {
            throw TorrentParseError.malformed(L10n.t("trailing data after bencode object"))
        }
        guard case .dictionary = value else {
            throw TorrentParseError.malformed(L10n.t("root object is not a dictionary"))
        }

        var infoRange: Range<Int>?
        var infoBytes: Data?
        if let info = value["info"] {
            // Повторно находим точный диапазон info: парсер запоминает его
            // при разборе корневого словаря.
            _ = info
            if let range = parser.infoRange {
                infoRange = range
                infoBytes = Data(data[range])
            } else {
                // Fallback: bencode(info) не совпадает с исходными байтами,
                // поэтому без диапазона info hash вычислить нельзя.
                throw TorrentParseError.malformed(L10n.t("failed to determine info range"))
            }
        }
        _ = start
        return ParsedBencode(value: value, infoRange: infoRange, infoBytes: infoBytes)
    }

    private var infoRange: Range<Int>?

    private mutating func parseValue(depth: Int) throws -> (BencodeValue, Int, Int) {
        guard depth <= Self.maxDepth else { throw TorrentParseError.tooDeep }
        guard index < bytes.count else {
            throw TorrentParseError.malformed(L10n.t("unexpected end of data"))
        }
        items += 1
        guard items <= Self.maxItems else { throw TorrentParseError.tooManyItems }

        let start = index
        switch bytes[index] {
        case UInt8(ascii: "i"):
            index += 1
            let integer = try parseInteger()
            return (.integer(integer), start, index)
        case UInt8(ascii: "l"):
            index += 1
            var values: [BencodeValue] = []
            while true {
                guard index < bytes.count else {
                    throw TorrentParseError.malformed(L10n.t("unterminated list"))
                }
                if bytes[index] == UInt8(ascii: "e") {
                    index += 1
                    return (.list(values), start, index)
                }
                let (value, _, _) = try parseValue(depth: depth + 1)
                values.append(value)
            }
        case UInt8(ascii: "d"):
            index += 1
            var values: [String: BencodeValue] = [:]
            while true {
                guard index < bytes.count else {
                    throw TorrentParseError.malformed(L10n.t("unterminated dictionary"))
                }
                if bytes[index] == UInt8(ascii: "e") {
                    index += 1
                    return (.dictionary(values), start, index)
                }
                let keyStart = index
                let (keyValue, _, keyEnd) = try parseValue(depth: depth + 1)
                guard case .bytes(let keyData) = keyValue,
                      let key = String(data: keyData, encoding: .utf8), !key.isEmpty else {
                    throw TorrentParseError.malformed(L10n.t("invalid dictionary key"))
                }
                let (value, valueStart, valueEnd) = try parseValue(depth: depth + 1)
                if key == "info", infoRange == nil, depth == 0 {
                    infoRange = valueStart..<valueEnd
                }
                values[key] = value
                _ = keyStart
                _ = keyEnd
            }
        case UInt8(ascii: "0")...UInt8(ascii: "9"):
            let data = try parseByteString()
            return (.bytes(data), start, index)
        default:
            throw TorrentParseError.malformed(L10n.t("unknown bencode token"))
        }
    }

    private mutating func parseInteger() throws -> Int64 {
        let start = index
        if index < bytes.count, bytes[index] == UInt8(ascii: "-") {
            index += 1
        }
        let digitsStart = index
        while index < bytes.count, bytes[index] >= UInt8(ascii: "0"), bytes[index] <= UInt8(ascii: "9") {
            index += 1
        }
        guard index < bytes.count, bytes[index] == UInt8(ascii: "e"), index > digitsStart else {
            throw TorrentParseError.malformed(L10n.t("invalid integer"))
        }
        let text = String(decoding: bytes[start..<index], as: UTF8.self)
        index += 1
        guard let value = Int64(text) else {
            throw TorrentParseError.malformed(L10n.t("integer overflow"))
        }
        return value
    }

    private mutating func parseByteString() throws -> Data {
        let lengthStart = index
        while index < bytes.count, bytes[index] >= UInt8(ascii: "0"), bytes[index] <= UInt8(ascii: "9") {
            index += 1
        }
        guard index < bytes.count, bytes[index] == UInt8(ascii: ":"), index > lengthStart else {
            throw TorrentParseError.malformed(L10n.t("invalid string length"))
        }
        let lengthText = String(decoding: bytes[lengthStart..<index], as: UTF8.self)
        index += 1
        guard let length = Int(lengthText), length >= 0 else {
            throw TorrentParseError.malformed(L10n.t("invalid string length"))
        }
        let remaining = bytes.count - index
        guard length <= remaining else {
            throw TorrentParseError.malformed(L10n.t("string extends beyond end of file"))
        }
        let end = index + length
        let data = Data(bytes[index..<end])
        index = end
        return data
    }
}

enum TorrentHash {
    static func infoHash(of infoBytes: Data) -> String {
        InsecureSHA1.hexDigest(infoBytes)
    }
}

/// SHA-1 нужен только для BitTorrent v1 info hash и не используется как
/// криптографическая защита. CryptoKit в этом таргете недоступен для
/// Insecure.SHA1 без импорта, поэтому используем минимальную реализацию.
enum InsecureSHA1 {
    static func hexDigest(_ data: Data) -> String {
        digest(data).map { String(format: "%02x", $0) }.joined()
    }

    static func digest(_ data: Data) -> [UInt8] {
        var message = [UInt8](data)
        let bitLength = UInt64(message.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 {
            message.append(0)
        }
        for shift in stride(from: 56, through: 0, by: -8) {
            message.append(UInt8((bitLength >> UInt64(shift)) & 0xFF))
        }

        var h0: UInt32 = 0x67452301
        var h1: UInt32 = 0xEFCDAB89
        var h2: UInt32 = 0x98BADCFE
        var h3: UInt32 = 0x10325476
        var h4: UInt32 = 0xC3D2E1F0

        var words = [UInt32](repeating: 0, count: 80)
        for chunkStart in stride(from: 0, to: message.count, by: 64) {
            for i in 0..<16 {
                let base = chunkStart + i * 4
                words[i] = (UInt32(message[base]) << 24)
                    | (UInt32(message[base + 1]) << 16)
                    | (UInt32(message[base + 2]) << 8)
                    | UInt32(message[base + 3])
            }
            for i in 16..<80 {
                words[i] = rotateLeft(words[i - 3] ^ words[i - 8] ^ words[i - 14] ^ words[i - 16], by: 1)
            }

            var a = h0
            var b = h1
            var c = h2
            var d = h3
            var e = h4

            for i in 0..<80 {
                let f: UInt32
                let k: UInt32
                switch i {
                case 0..<20:
                    f = (b & c) | ((~b) & d)
                    k = 0x5A827999
                case 20..<40:
                    f = b ^ c ^ d
                    k = 0x6ED9EBA1
                case 40..<60:
                    f = (b & c) | (b & d) | (c & d)
                    k = 0x8F1BBCDC
                default:
                    f = b ^ c ^ d
                    k = 0xCA62C1D6
                }
                let temp = rotateLeft(a, by: 5) &+ f &+ e &+ k &+ words[i]
                e = d
                d = c
                c = rotateLeft(b, by: 30)
                b = a
                a = temp
            }

            h0 = h0 &+ a
            h1 = h1 &+ b
            h2 = h2 &+ c
            h3 = h3 &+ d
            h4 = h4 &+ e
        }

        var result: [UInt8] = []
        result.reserveCapacity(20)
        for value in [h0, h1, h2, h3, h4] {
            result.append(UInt8((value >> 24) & 0xFF))
            result.append(UInt8((value >> 16) & 0xFF))
            result.append(UInt8((value >> 8) & 0xFF))
            result.append(UInt8(value & 0xFF))
        }
        return result
    }

    private static func rotateLeft(_ value: UInt32, by count: UInt32) -> UInt32 {
        (value << count) | (value >> (32 - count))
    }
}
