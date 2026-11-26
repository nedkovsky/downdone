import Foundation

enum AppAccountStoreError: LocalizedError {
    case cannotEncode
    case cannotWrite

    var errorDescription: String? {
        switch self {
        case .cannotEncode: L10n.t("Could not encode connections JSON.")
        case .cannotWrite: L10n.t("Could not write connections file.")
        }
    }
}

/// Метаданные подключений приложения. Токены здесь не хранятся.
struct AppAccountStore: Sendable {
    let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let directory = ApplicationPaths.dataDirectory()
            self.fileURL = directory.appendingPathComponent("accounts.json")
        }
    }

    func load() -> [AppAccountRecord] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        guard let rawObject = try? JSONSerialization.jsonObject(with: data),
              let rawArray = rawObject as? [Any] else {
            quarantineCorruptFile()
            return []
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        var records: [AppAccountRecord] = []
        for item in rawArray {
            guard let itemData = try? JSONSerialization.data(withJSONObject: item) else { continue }
            if let record = try? decoder.decode(AppAccountRecord.self, from: itemData) {
                records.append(record)
            }
        }
        return records
    }

    func save(_ records: [AppAccountRecord]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]

        guard let data = try? encoder.encode(records) else {
            throw AppAccountStoreError.cannotEncode
        }

        do {
            try SecureFiles.writePrivateAtomic(data, to: fileURL)
        } catch {
            throw AppAccountStoreError.cannotWrite
        }
    }

    private func quarantineCorruptFile() {
        let timestamp = Int(Date().timeIntervalSince1970)
        let backup = fileURL
            .deletingLastPathComponent()
            .appendingPathComponent("accounts.corrupt-\(timestamp).json")
        try? FileManager.default.moveItem(at: fileURL, to: backup)
    }
}
