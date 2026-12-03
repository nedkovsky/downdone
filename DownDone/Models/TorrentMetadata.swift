import Foundation

struct TorrentPrivacyModes: Equatable, Sendable {
    let requireEncryption: Bool
    let anonymousMode: Bool
}

/// Откуда получены метаданные торрента: magnet-ссылка или локальный .torrent.
enum TorrentSourceKind: String, Codable, Hashable, Sendable {
    case magnet
    case torrentFile

    var title: String {
        switch self {
        case .magnet: L10n.t("Magnet link")
        case .torrentFile: L10n.t("Torrent file")
        }
    }
}

/// Один файл внутри торрента. Индекс совпадает с индексом aria2 (1-based).
/// `pathComponents` — исходный относительный путь внутри торрента.
struct TorrentFile: Codable, Hashable, Sendable, Identifiable {
    let index: Int
    let pathComponents: [String]
    let length: Int64

    var id: Int { index }

    var displayPath: String {
        pathComponents.isEmpty ? "" : pathComponents.joined(separator: "/")
    }
}

/// Проверенные метаданные торрента. Не содержит tracker passkeys, web seed
/// URL, peer-адресов и RPC-секретов. Может сохраняться в историю.
struct TorrentMetadata: Codable, Hashable, Sendable {
    let infoHash: String
    let name: String
    /// Исходное имя торрента. aria2 использует его для control-файла
    /// `<controlName>.aria2`, даже если выходные пути переименованы.
    let controlName: String
    let files: [TorrentFile]
    let totalSize: Int64
    let pieceLength: Int64
    let isPrivate: Bool
    let sourceKind: TorrentSourceKind
    /// Очищенная magnet-ссылка без локальных/приватных tracker'ов и web seed.
    let sanitizedMagnet: String?
    /// Безопасные предупреждения (например, «локальные трекеры пропущены»).
    let warnings: [String]

    var isMultiFile: Bool {
        files.count > 1 || files.contains { !$0.pathComponents.isEmpty }
    }

    var fileCount: Int { files.count }

    func file(at index: Int) -> TorrentFile? {
        files.first { $0.index == index }
    }

    var shortInfoHash: String {
        String(infoHash.prefix(12)) + "…"
    }
}

/// Безопасный план вывода: какие имена реально получит aria2.
/// Сохраняется в задании, чтобы продолжение после перезапуска использовало
/// те же пути.
struct TorrentOutputPlan: Codable, Hashable, Sendable {
    let rootName: String
    /// Имя control-файла aria2 без суффикса .aria2 (исходное имя торрента).
    let controlName: String
    let isDirectory: Bool
    /// Индекс файла aria2 → относительный путь от каталога назначения.
    let relativePaths: [Int: String]
    /// Предупреждения об переименовании/усечении имён.
    let warnings: [String]
}

/// Всё, что нужно заданию, чтобы скачать торрент и восстановиться после
/// перезапуска. Выбранные файлы — индексы aria2.
struct TorrentJobInfo: Codable, Hashable, Sendable {
    let metadata: TorrentMetadata
    var selectedIndices: [Int]
    let output: TorrentOutputPlan

    var selectedFiles: [TorrentFile] {
        let set = Set(selectedIndices)
        return metadata.files.filter { set.contains($0.index) }
    }

    var selectedSize: Int64 {
        selectedFiles.reduce(into: Int64(0)) { result, file in
            let (sum, overflow) = result.addingReportingOverflow(file.length)
            result = overflow ? Int64.max : sum
        }
    }

    var selectedFileCount: Int { selectedFiles.count }

    var allFilesSelected: Bool {
        selectedIndices.count == metadata.files.count
    }

    func isSelected(_ index: Int) -> Bool {
        selectedIndices.contains(index)
    }
}

/// Дерево директорий для интерфейса выбора файлов.
struct TorrentTreeNode: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let file: TorrentFile?
    let children: [TorrentTreeNode]

    var isDirectory: Bool { file == nil }

    /// Все индексы файлов в этом узле (для выбора директории).
    var fileIndices: [Int] {
        if let file { return [file.index] }
        return children.flatMap(\.fileIndices)
    }

    var totalSize: Int64 {
        if let file { return file.length }
        return children.reduce(into: Int64(0)) { result, node in
            let (sum, overflow) = result.addingReportingOverflow(node.totalSize)
            result = overflow ? Int64.max : sum
        }
    }
}

enum TorrentTreeBuilder {
    /// Строит дерево по относительным путям файлов. Для однофайлового
    /// торрента возвращает один узел-файл с именем торрента.
    static func build(metadata: TorrentMetadata) -> [TorrentTreeNode] {
        if !metadata.isMultiFile {
            guard let file = metadata.files.first else { return [] }
            return [
                TorrentTreeNode(
                    id: "file-\(file.index)",
                    name: metadata.name,
                    file: file,
                    children: []
                )
            ]
        }

        let root = MutableNode(name: metadata.name, file: nil, path: "root")
        for file in metadata.files {
            root.insert(file: file, components: file.pathComponents)
        }
        return root.children.map(\.frozen)
    }

    private final class MutableNode {
        let name: String
        let file: TorrentFile?
        let path: String
        var children: [MutableNode] = []

        init(name: String, file: TorrentFile?, path: String) {
            self.name = name
            self.file = file
            self.path = path
        }

        func insert(file: TorrentFile, components: [String]) {
            guard let first = components.first else {
                let childPath = path + "/" + file.displayPath
                children.append(MutableNode(name: file.displayPath, file: file, path: childPath))
                return
            }
            let rest = Array(components.dropFirst())
            if let existing = children.first(where: { $0.name == first }) {
                existing.insert(file: file, components: rest)
                return
            }
            let childPath = path + "/" + first
            let node = MutableNode(name: first, file: rest.isEmpty ? file : nil, path: childPath)
            children.append(node)
            if !rest.isEmpty {
                node.insert(file: file, components: rest)
            }
        }

        var frozen: TorrentTreeNode {
            let identifier = "node-\(path)"
            let sorted = children.sorted { lhs, rhs in
                if lhs.file == nil, rhs.file != nil { return true }
                if lhs.file != nil, rhs.file == nil { return false }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            return TorrentTreeNode(
                id: identifier,
                name: name,
                file: file,
                children: sorted.map(\.frozen)
            )
        }
    }
}
