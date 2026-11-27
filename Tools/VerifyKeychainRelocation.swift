import Foundation
import Security

/// Run with scripts/verify-keychain-relocation.sh [signed DownDone.app].
/// The probe uses its own bundle identifier and a unique synthetic Keychain item.
@main
struct VerifyKeychainRelocation {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func main() {
        do {
            let args = Array(CommandLine.arguments.dropFirst())
            if args.count == 3, args[0] == "--probe", let id = UUID(uuidString: args[2]) {
                try probe(args[1], id: id)
            } else if args.count == 1 {
                try verify(signingLike: args[0])
            } else {
                throw Failure(message: "Expected the path to a signed DownDone.app")
            }
        } catch {
            FileHandle.standardError.write(Data("FAIL: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func probe(_ operation: String, id: UUID) throws {
        guard SecKeychainSetUserInteractionAllowed(false) == errSecSuccess else {
            throw Failure(message: "Could not disable Keychain interaction for the fixture")
        }
        let store = KeychainStore(service: "com.denbych.DownDone.relocation-test.\(id.uuidString)")
        let first = "initial-\(id.uuidString)"
        let second = "updated-\(id.uuidString)"
        switch operation {
        case "create":
            guard try store.readToken(for: id) == nil else { throw Failure(message: "Fixture already exists") }
            try store.saveToken(first, for: id)
        case "read-and-update":
            guard try store.readToken(for: id) == first else { throw Failure(message: "Initial fixture value mismatch") }
            try store.saveToken(second, for: id)
        case "check":
            guard try store.readToken(for: id) == second else { throw Failure(message: "Updated fixture value mismatch") }
        case "check-denied":
            do {
                _ = try store.readToken(for: id)
                throw Failure(message: "Another signing identity could read the fixture")
            } catch let error as KeychainError {
                guard [errSecAuthFailed, errSecInteractionNotAllowed].contains(error.status) else { throw error }
            }
        case "clean":
            try store.deleteToken(for: id)
        default:
            throw Failure(message: "Unknown fixture operation")
        }
    }

    private static func verify(signingLike app: String) throws {
        let signature = try run("/usr/bin/codesign", ["-dvv", app])
        let identity: String
        if signature.contains("Signature=adhoc") {
            identity = "-"
        } else if let authority = signature.split(separator: "\n").first(where: { $0.hasPrefix("Authority=") }) {
            identity = String(authority.dropFirst("Authority=".count))
        } else {
            throw Failure(message: "Could not identify the reference app signature")
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("DownDone-ACL-\(UUID())")
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        let id = UUID().uuidString
        let a = root.appendingPathComponent("installed/Probe.app")
        let b = root.appendingPathComponent("moved/Probe.app")
        let executable = "Contents/MacOS/Probe"
        let binaryA = a.appendingPathComponent(executable)
        let binaryB = b.appendingPathComponent(executable)
        let bundleID = "com.denbych.DownDone.keychain-relocation-test"
        try fm.createDirectory(at: binaryA.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: b.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let selfURL = Bundle.main.executableURL else { throw Failure(message: "Missing probe executable") }
        try fm.copyItem(at: selfURL, to: binaryA)
        let info: [String: String] = [
            "CFBundleExecutable": "Probe", "CFBundleIdentifier": bundleID,
            "CFBundlePackageType": "APPL", "CFBundleVersion": "1"
        ]
        let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try infoData.write(to: a.appendingPathComponent("Contents/Info.plist"))
        _ = try run("/usr/bin/codesign", ["--force", "--timestamp=none", "--sign", identity, a.path])
        _ = try run(binaryA.path, ["--probe", "create", id])
        var cleanupBinary = binaryA
        do {
            try fm.moveItem(at: a, to: b)
            cleanupBinary = binaryB
            _ = try run(binaryB.path, ["--probe", "read-and-update", id])
            print("PASS: moved \(identity == "-" ? "ad-hoc" : "certificate-signed") app read and updated the fixture with prompts disabled")
            try fm.copyItem(at: b, to: a)
            _ = try run(binaryA.path, ["--probe", "check", id])
            print("PASS: original path read the update")
            // A different code identifier must not inherit either app's ACL.
            _ = try run("/usr/bin/codesign", ["--force", "--timestamp=none", "--identifier", bundleID + ".other",
                                              "--sign", identity, a.path])
            _ = try run(binaryA.path, ["--probe", "check-denied", id])
            print("PASS: different signed identity was denied")
        } catch {
            _ = try run(cleanupBinary.path, ["--probe", "clean", id])
            throw error
        }
        _ = try run(cleanupBinary.path, ["--probe", "clean", id])
    }

    private static func run(_ executable: String, _ args: [String]) throws -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: output, as: UTF8.self)
        guard process.terminationStatus == 0 else { throw Failure(message: text) }
        return text
    }
}
