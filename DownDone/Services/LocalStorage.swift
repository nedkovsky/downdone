import Foundation

struct LocalDisk: Identifiable, Sendable {
    let url: URL
    let name: String
    let uuid: String?
    let isExternal: Bool
    let freeBytes: Int64?

    var id: String { url.path }
}

struct LocalFileEntry: Identifiable, Sendable {
    let url: URL
    let name: String
    let isDirectory: Bool
    let size: Int64?

    var id: URL { url }
}

enum LocalStorage {
    private static let volumeKeys: Set<URLResourceKey> = [
        .volumeNameKey, .volumeUUIDStringKey, .volumeIsInternalKey,
        .volumeIsLocalKey, .volumeIsRemovableKey, .volumeIsEjectableKey,
        .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey
    ]

    static func mountedDisks() -> [LocalDisk] {
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: Array(volumeKeys), options: .skipHiddenVolumes
        ) ?? []
        return urls.compactMap { url in
            guard let values = try? url.resourceValues(forKeys: volumeKeys),
                  values.volumeIsLocal != false else { return nil }
            return LocalDisk(
                url: url,
                name: values.volumeName ?? url.lastPathComponent,
                uuid: values.volumeUUIDString?.lowercased(),
                isExternal: values.volumeIsInternal == false
                    || values.volumeIsRemovable == true || values.volumeIsEjectable == true,
                freeBytes: freeBytes(from: values)
            )
        }.sorted {
            if $0.isExternal != $1.isExternal { return !$0.isExternal }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    static func isStillMounted(_ disk: LocalDisk) -> Bool {
        let root = URL(fileURLWithPath: disk.url.path, isDirectory: true)
        guard let values = try? root.resourceValues(forKeys: [.isVolumeKey, .volumeUUIDStringKey]),
              values.allValues[.isVolumeKey] as? Bool == true else { return false }
        return disk.uuid == nil || values.volumeUUIDString?.lowercased() == disk.uuid
    }

    static func freeBytes(at url: URL) -> Int64? {
        // Never walk to an ancestor. A disconnected destination under /Volumes
        // would otherwise report available space on the system volume.
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey
        ]
        guard let values = try? URL(fileURLWithPath: url.path).resourceValues(forKeys: keys),
              values.isDirectory == true else { return nil }
        return freeBytes(from: values)
    }

    private static func freeBytes(from values: URLResourceValues) -> Int64? {
        let available = values.volumeAvailableCapacityForImportantUsage
            ?? values.volumeAvailableCapacity.map(Int64.init)
        return available.map { max(0, $0) }
    }

    static func entries(in directory: URL) throws -> [LocalFileEntry] {
        let keys: Set<URLResourceKey> = [.localizedNameKey, .isDirectoryKey, .fileSizeKey]
        let urls = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: Array(keys), options: .skipsHiddenFiles
        )
        return try urls.map { url in
            try Task.checkCancellation()
            let values = try? url.resourceValues(forKeys: keys)
            let isDirectory = values?.isDirectory == true
            return LocalFileEntry(
                url: url,
                name: values?.localizedName ?? url.lastPathComponent,
                isDirectory: isDirectory,
                size: isDirectory ? nil : values?.fileSize.map(Int64.init)
            )
        }.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
}
