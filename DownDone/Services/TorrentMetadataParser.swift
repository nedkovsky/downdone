import Foundation

/// Разбор и проверка .torrent без обращения к сети. Все пути, размеры и
/// сетевые адреса проверяются до запуска aria2.
enum TorrentMetadataParser {
    static let maxFiles = 10_000

    static func parse(
        data: Data,
        sourceKind: TorrentSourceKind,
        sanitizedMagnet: String? = nil,
        policy: TorrentNetworkPolicy = .production
    ) throws -> TorrentMetadata {
        let parsed = try BencodeParser.parse(data)
        guard let root = parsed.value.dictionaryValue else {
            throw TorrentParseError.malformed(L10n.t("root is not a dictionary"))
        }
        guard let info = root["info"]?.dictionaryValue else {
            throw TorrentParseError.missingField("info")
        }
        guard let infoBytes = parsed.infoBytes else {
            throw TorrentParseError.malformed(L10n.t("missing info bytes"))
        }
        let infoHash = TorrentHash.infoHash(of: infoBytes)

        guard let rawName = decodeTorrentString(preferred: info["name.utf-8"], fallback: info["name"]),
              !rawName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              rawName.utf8.count <= 1024 else {
            throw TorrentParseError.invalidField("info.name")
        }

        guard let pieceLength = info["piece length"]?.integerValue, pieceLength > 0 else {
            throw TorrentParseError.invalidField("info.piece length")
        }

        let isPrivate = (info["private"]?.integerValue ?? 0) != 0

        let piecesData: Data
        if case .bytes(let data)? = info["pieces"] {
            piecesData = data
        } else if info["meta version"]?.integerValue == 2 || info["file tree"] != nil {
            throw TorrentParseError.unsupported(L10n.t("BitTorrent v2 torrents without v1 compatibility are not supported yet"))
        } else {
            throw TorrentParseError.invalidField("info.pieces")
        }

        var rawFiles: [(components: [String], length: Int64)] = []
        var totalSize: Int64 = 0
        var isMultiFile = false

        if let filesValue = info["files"] {
            guard let files = filesValue.listValue else {
                throw TorrentParseError.invalidField("info.files")
            }
            isMultiFile = true
            guard !files.isEmpty else { throw TorrentParseError.noFiles }
            guard files.count <= maxFiles else {
                throw TorrentParseError.tooManyItems
            }

            for fileValue in files {
                guard let file = fileValue.dictionaryValue else {
                    throw TorrentParseError.malformed(L10n.t("file entry is not a dictionary"))
                }
                guard let length = file["length"]?.integerValue, length >= 0 else {
                    throw TorrentParseError.invalidField("length")
                }
                guard let pathValue = file["path.utf-8"]?.listValue ?? file["path"]?.listValue,
                      !pathValue.isEmpty else {
                    throw TorrentParseError.invalidField("path")
                }
                let components: [String] = try pathValue.map { value in
                    guard let component = decodeTorrentString(preferred: nil, fallback: value),
                          !component.isEmpty else {
                        throw TorrentParseError.invalidField("path")
                    }
                    return component
                }
                try TorrentPathPolicy.validateRawPath(
                    components,
                    allowEmptyForSingleFile: false
                )
                let (sum, overflow) = totalSize.addingReportingOverflow(length)
                guard !overflow else { throw TorrentParseError.sizeOverflow }
                totalSize = sum
                rawFiles.append((components, length))
            }
        } else if let length = info["length"]?.integerValue {
            guard length >= 0 else { throw TorrentParseError.invalidField("length") }
            totalSize = length
            rawFiles.append(([], length))
        } else {
            throw TorrentParseError.missingField(L10n.t("length or files"))
        }

        guard filesCount(rawFiles) <= maxFiles else {
            throw TorrentParseError.tooManyItems
        }
        let pieceCount = piecesData.count / 20
        guard piecesData.count % 20 == 0 else {
            throw TorrentParseError.invalidField("pieces")
        }
        let expectedPieces: Int
        if totalSize == 0 {
            expectedPieces = 0
        } else {
            let (rounded, overflow) = totalSize.addingReportingOverflow(pieceLength - 1)
            guard !overflow else { throw TorrentParseError.sizeOverflow }
            let quotient = rounded / pieceLength
            guard quotient <= Int64(Int.max) else { throw TorrentParseError.sizeOverflow }
            expectedPieces = Int(quotient)
        }
        guard pieceCount == expectedPieces else {
            throw TorrentParseError.invalidField(L10n.t("pieces (size mismatch)"))
        }

        try validateNetworkMetadata(
            root: root,
            policy: policy,
            isPrivate: isPrivate
        )

        try TorrentPathPolicy.validateControlName(rawName)
        let planResult = try TorrentPathPolicy.makePlan(
            torrentName: rawName,
            controlName: rawName,
            rawFiles: rawFiles,
            isMultiFile: isMultiFile
        )

        return TorrentMetadata(
            infoHash: infoHash,
            name: planResult.metadataName,
            controlName: rawName,
            files: planResult.files,
            totalSize: totalSize,
            pieceLength: pieceLength,
            isPrivate: isPrivate,
            sourceKind: sourceKind,
            sanitizedMagnet: sanitizedMagnet,
            warnings: planResult.plan.warnings
        )
    }

    private static func filesCount(
        _ files: [(components: [String], length: Int64)]
    ) -> Int {
        files.count
    }

    /// Декодирует текстовое поле торрента: сначала `*.utf-8` (если есть),
    /// затем основное поле как UTF-8, и в крайнем случае Windows-1251
    /// (старые раздачи uTorrent / BitComet с RuTracker).
    private static func decodeTorrentString(
        preferred: BencodeValue?,
        fallback: BencodeValue?
    ) -> String? {
        if case .bytes(let utf8Bytes)? = preferred,
           let text = String(data: utf8Bytes, encoding: .utf8),
           !text.isEmpty {
            return text
        }
        guard case .bytes(let rawBytes)? = fallback else { return nil }
        if let text = String(data: rawBytes, encoding: .utf8) {
            return text
        }
        return String(data: rawBytes, encoding: .windowsCP1251)
    }

    private static func isIgnorableTrackerURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return true
        }
        if let scheme = URL(string: trimmed)?.scheme?.lowercased(),
           scheme == "ws" || scheme == "wss" {
            return true
        }
        return TorrentNetworkPolicy.isBenignRetrackerURL(trimmed)
    }

    private static func validateNetworkMetadata(
        root: [String: BencodeValue],
        policy: TorrentNetworkPolicy,
        isPrivate: Bool
    ) throws {
        if let announce = root["announce"] {
            guard let value = announce.stringValue else {
                throw TorrentParseError.invalidField("announce")
            }
            if !isIgnorableTrackerURL(value) {
                guard policy.validateTracker(value) else {
                    throw TorrentParseError.unsafeNetworkAddress(value)
                }
            }
        }

        if let announceList = root["announce-list"]?.listValue {
            for tier in announceList {
                guard let tierList = tier.listValue else {
                    throw TorrentParseError.invalidField("announce-list")
                }
                for item in tierList {
                    guard let value = item.stringValue else {
                        throw TorrentParseError.invalidField("announce-list")
                    }
                    if !isIgnorableTrackerURL(value) {
                        guard policy.validateTracker(value) else {
                            throw TorrentParseError.unsafeNetworkAddress(value)
                        }
                    }
                }
            }
        }

        if let urlList = root["url-list"] {
            let seeds: [String]
            if let value = urlList.stringValue {
                seeds = [value]
            } else if let list = urlList.listValue {
                seeds = try list.map { item in
                    guard let value = item.stringValue else {
                        throw TorrentParseError.invalidField("url-list")
                    }
                    return value
                }
            } else {
                throw TorrentParseError.invalidField("url-list")
            }
            for seed in seeds where !seed.isEmpty {
                guard policy.validateWebSeed(seed) else {
                    throw TorrentParseError.unsafeNetworkAddress(seed)
                }
            }
        }

        if let httpSeeds = root["httpseeds"]?.listValue {
            for item in httpSeeds {
                guard let value = item.stringValue else {
                    throw TorrentParseError.invalidField("httpseeds")
                }
                guard policy.validateWebSeed(value) else {
                    throw TorrentParseError.unsafeNetworkAddress(value)
                }
            }
        }

        if isPrivate {
            // Private-торрент не должен опираться на DHT/PEX; проверка
            // самого флага выполняется движком (aria2 отключает их сам).
        }
    }
}
