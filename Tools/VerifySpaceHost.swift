import Foundation

@main
struct VerifySpaceHost {
    @MainActor static func main() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = SharedSpacesManager(storeDirectoryURL: root, keyStore: InMemorySharedSpaceKeyStore())
        let host = try await manager.createHostedSpace(title: "Loopback", organizerName: "Host",
            origin: URL(string: "http://127.0.0.1:\(CommandLine.arguments[1])")!)
        let id = manager.selectedSpaceId!
        for try await command in FileHandle.standardInput.bytes.lines {
            if command == "stop" { break }
            if command == "rotate" { try await manager.rotateHostedInvite(spaceId: id) }
            let (link, pin) = await host.invitation()
            manager.reloadFromStore()
            precondition(manager.activeInviteLinks[id] == link)
            let count = manager.spaces.first!.members.filter { $0.status == .approved }.count
            let reply = ["url": link.shareableURL.absoluteString, "pin": pin, "members": String(count)]
            FileHandle.standardOutput.write(try JSONEncoder().encode(reply) + Data([10]))
        }
        manager.stopHosting(spaceId: id)
        await host.stop()

    }
}
