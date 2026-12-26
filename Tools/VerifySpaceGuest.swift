import Foundation

@main
struct VerifySpaceGuest {
    enum Failure: Error { case invalidInput, rejected, timeout, invalidSnapshot }
    struct Input: Decodable { let url: String; let pin: String }
    enum Signal: Sendable {
        case guest(SharedSpaceGuestSession.Event)
        case rtc(P2PTransportEvent)
        case timeout
    }

    static func main() async throws {
        let rtc = CommandLine.arguments.contains("--webrtc")
        guard let line = readLine() else { throw Failure.invalidInput }
        let input = try JSONDecoder().decode(Input.self, from: Data(line.utf8))
        let invite = try SharedSpaceInviteLink.parse(input.url)
        precondition((try? SharedSpaceGuestSession.stunServers([["urls": "turn:example.org"]])) == nil)
        precondition((try? SharedSpaceGuestSession(link: invite, name: "Guest", pin: "１２３４")) == nil)
        let guest = try SharedSpaceGuestSession(link: invite, name: "Guest", pin: input.pin)
        do { try await guest.answer(sdp: "v=0"); throw Failure.rejected }
        catch SharedSpaceGuestSession.Failure.notAdmitted {}
        let (signals, sink) = AsyncStream<Signal>.makeStream()
        let deadline = Task {
            try await Task.sleep(for: .seconds(15))
            sink.yield(.timeout)
        }
        let reader = Task {
            try await guest.run { event in sink.yield(.guest(event)) }
        }
        var peer: (any P2PDataChannelTransport)?
        var forward: Task<Void, Never>?
        defer {
            deadline.cancel()
            forward?.cancel()
            peer?.close()
            sink.finish()
            reader.cancel()
        }
        var count = 0, pages = 0
        var checking = false
        var pending = false
        var admitted = false
        var candidates: [(String, String?)] = []
        var receivedOffer = false
        var receivedICE = false
        for await signal in signals {
            switch signal {
            case .timeout: throw Failure.timeout
            case .guest(.checking): checking = true
            case .guest(.waitingForApproval): pending = true
            case .guest(.admitted(let auth)):
                guard checking, rtc || (pending && auth.role == .viewer) else { throw Failure.rejected }
                admitted = true
                if rtc {
                    #if DOWNDONE_WEBRTC_LINKED
                    let transport = try P2PDefaultTransport.makeSpaceTransport(iceServers: [])
                    peer = transport
                    forward = Task {
                        for await event in transport.events { sink.yield(.rtc(event)) }
                    }
                    #else
                    throw P2PShareError.transportUnavailable
                    #endif
                }
            case .guest(.offer(let sdp)):
                guard admitted else { throw Failure.rejected }
                if let peer {
                    try peer.setRemoteDescription(sdp: sdp, type: "offer")
                    for (candidate, mid) in candidates {
                        try peer.addRemoteCandidate(candidate: candidate, sdpMid: mid)
                    }
                    candidates.removeAll()
                } else {
                    try await guest.answer(sdp: sdp)
                }
                receivedOffer = true
            case .guest(.ice(let candidate, let mid, let index)):
                if let peer {
                    if receivedOffer { try peer.addRemoteCandidate(candidate: candidate, sdpMid: mid) }
                    else { candidates.append((candidate, mid)) }
                } else {
                    try await guest.sendIce(candidate: candidate, sdpMid: mid, sdpMLineIndex: index)
                }
                receivedICE = true
            case .guest(.ended(let code)):
                guard !rtc && code == "SPACE_PAUSED" && receivedOffer && receivedICE else { throw Failure.rejected }
                try await reader.value
                print("PASS Swift guest: manual approval, viewer role, signed answer, ICE, pause")
                return
            case .rtc(.localDescription(let sdp, let type)):
                guard type == "answer" else { throw Failure.rejected }
                try await guest.answer(sdp: sdp)
            case .rtc(.localCandidate(let candidate, let mid)):
                try await guest.sendIce(candidate: candidate, sdpMid: mid, sdpMLineIndex: 0)
            case .rtc(.dataChannelOpen):
                try peer?.send(Data(#"{"type":"SPACE_SYNC_REQUEST"}"#.utf8))
            case .rtc(.dataChannelMessage(let bytes)):
                guard let frame = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                      frame["type"] as? String == "SPACE_CATALOG_SNAPSHOT",
                      let revision = frame["revision"] as? String, frame["offset"] as? Int == count,
                      let items = frame["items"] as? [[String: Any]], !items.isEmpty else { throw Failure.invalidSnapshot }
                pages += 1
                for item in items {
                    guard item["title"] as? String == "Note \(count)",
                          item["note_text"] as? String == String(repeating: "Ж", count: 12500),
                          item["board_x"] as? Int == count * 300, item["board_y"] as? Int == -42
                    else { throw Failure.invalidSnapshot }
                    count += 1
                }
                if let next = frame["next"] as? Int {
                    guard next == count else { throw Failure.invalidSnapshot }
                    let request: [String: Any] = ["type": "SPACE_SYNC_REQUEST", "revision": revision, "offset": next]
                    try peer?.send(JSONSerialization.data(withJSONObject: request))
                    continue
                }
                guard count == 12, pages > 1 else { throw Failure.invalidSnapshot }
                await guest.stop()
                try await reader.value
                print("PASS Swift guest: direct WebRTC channel, \(pages) pages, \(count) notes and coordinates")
                return
            case .rtc(.error), .rtc(.dataChannelClosed), .rtc(.connectionStateChanged(.failed)):
                throw Failure.rejected
            default: break
            }
        }
        throw Failure.rejected
    }
}
