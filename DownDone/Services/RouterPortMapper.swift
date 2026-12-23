import Darwin
import Foundation
import Security

enum RouterPortProtocol: String, Sendable, Equatable {
    case udp = "UDP"
    case tcp = "TCP"
}

enum RouterPortMappingKind: String, Sendable, Equatable {
    case natPmp = "NAT-PMP"
    case upnpIgd = "UPnP IGD"
}

struct RouterPortMappingLease: Sendable, Equatable {
    let kind: RouterPortMappingKind
    let protocolKind: RouterPortProtocol
    let internalPort: UInt16
    let externalPort: UInt16
    let gatewayIP: String
    let upnpControlURL: URL?
    let upnpServiceType: String?

    func release() async {
        await RouterPortMapper.release(self)
    }
}

/// Минималистичный временный проброс портов на домашнем роутере (NAT-PMP RFC 6886 и UPnP IGD).
/// Строгая защита от SSRF: обращения допускаются ТОЛЬКО к приватным адресам LAN RFC1918
/// (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`) по `http://`.
enum RouterPortMapper {
    static let natPmpPort: UInt16 = 5351
    static let ssdpMulticastIP = "239.255.255.250"
    static let ssdpPort: UInt16 = 1900

    private static let supportedUPnPServices = [
        "urn:schemas-upnp-org:service:WANIPConnection:2",
        "urn:schemas-upnp-org:service:WANIPConnection:1",
        "urn:schemas-upnp-org:service:WANPPPConnection:1"
    ]

    /// Разрешены исключительно RFC1918 LAN IPv4 (loopback, link-local, CGNAT и публичные IP отклоняются).
    static func isPrivateLANIPv4(_ ip: String) -> Bool {
        let parts = ip.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.count <= 3,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let value = UInt8(part) else {
                return false
            }
            if part.count > 1 && part.hasPrefix("0") { return false }
            octets.append(value)
        }
        if octets[0] == 10 { return true }
        if octets[0] == 172 && (16...31).contains(octets[1]) { return true }
        if octets[0] == 192 && octets[1] == 168 { return true }
        return false
    }

    // MARK: - Pure NAT-PMP helpers (RFC 6886)

    static func buildNatPmpMappingPacket(
        protocolKind: RouterPortProtocol,
        internalPort: UInt16,
        externalPort: UInt16,
        lifetimeSeconds: UInt32
    ) -> Data {
        var data = Data(capacity: 12)
        data.append(0) // version 0
        data.append(protocolKind == .udp ? 1 : 2) // opcode: 1=UDP, 2=TCP
        data.append(0) // reserved
        data.append(0) // reserved
        appendUInt16BE(&data, internalPort)
        appendUInt16BE(&data, externalPort)
        appendUInt32BE(&data, lifetimeSeconds)
        return data
    }

    static func parseNatPmpMappingResponse(
        _ data: Data
    ) -> (resultCode: UInt16, internalPort: UInt16, externalPort: UInt16, lifetime: UInt32)? {
        guard data.count >= 16 else { return nil }
        let bytes = [UInt8](data)
        guard bytes[0] == 0 else { return nil }
        guard bytes[1] == 129 || bytes[1] == 130 else { return nil } // 128 + opcode
        let resultCode = (UInt16(bytes[2]) << 8) | UInt16(bytes[3])
        // bytes[4..7] = epoch
        let internalPort = (UInt16(bytes[8]) << 8) | UInt16(bytes[9])
        let externalPort = (UInt16(bytes[10]) << 8) | UInt16(bytes[11])
        let lifetime = (UInt32(bytes[12]) << 24)
            | (UInt32(bytes[13]) << 16)
            | (UInt32(bytes[14]) << 8)
            | UInt32(bytes[15])
        return (resultCode, internalPort, externalPort, lifetime)
    }

    // MARK: - Pure UPnP IGD helpers

    static func parseSSDPHeaders(_ raw: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in raw.components(separatedBy: CharacterSet.newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let colon = trimmed.firstIndex(of: ":") else { continue }
            let key = String(trimmed[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            let val = String(trimmed[trimmed.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            if !key.isEmpty && !val.isEmpty {
                result[key] = val
            }
        }
        return result
    }

    static func validateLocalControlURL(_ rawURL: String, baseURL: URL) -> URL? {
        guard let baseScheme = baseURL.scheme?.lowercased(), baseScheme == "http",
              let baseHost = baseURL.host, isPrivateLANIPv4(baseHost) else {
            return nil
        }
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL,
              resolved.scheme?.lowercased() == "http",
              let host = resolved.host,
              isPrivateLANIPv4(host),
              resolved.user == nil,
              resolved.password == nil else {
            return nil
        }
        return resolved
    }

    static func extractUPnPControlInfo(
        xml: String,
        baseURL: URL
    ) -> (controlURL: URL, serviceType: String)? {
        for serviceType in supportedUPnPServices {
            var searchStart = xml.startIndex
            while let typeRange = xml.range(of: serviceType, range: searchStart..<xml.endIndex) {
                searchStart = typeRange.upperBound
                let tail = xml[typeRange.upperBound...]
                let blockEnd = tail.range(of: "</service>", options: .caseInsensitive)?.lowerBound ?? tail.endIndex
                let block = String(tail[..<blockEnd])
                guard let openRange = block.range(of: "<controlURL>", options: .caseInsensitive),
                      let closeRange = block.range(of: "</controlURL>", options: .caseInsensitive, range: openRange.upperBound..<block.endIndex) else {
                    continue
                }
                let rawControl = String(block[openRange.upperBound..<closeRange.lowerBound])
                if let url = validateLocalControlURL(rawControl, baseURL: baseURL) {
                    return (url, serviceType)
                }
            }
        }
        return nil
    }

    static func buildUPnPAddPortMappingSOAP(
        serviceType: String,
        protocolKind: RouterPortProtocol,
        externalPort: UInt16,
        internalPort: UInt16,
        internalClient: String,
        lifetimeSeconds: UInt32,
        description: String = "DownDone P2P"
    ) -> String {
        """
        <?xml version="1.0"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
        <s:Body>
        <u:AddPortMapping xmlns:u="\(serviceType)">
        <NewRemoteHost></NewRemoteHost>
        <NewExternalPort>\(externalPort)</NewExternalPort>
        <NewProtocol>\(protocolKind.rawValue)</NewProtocol>
        <NewInternalPort>\(internalPort)</NewInternalPort>
        <NewInternalClient>\(internalClient)</NewInternalClient>
        <NewEnabled>1</NewEnabled>
        <NewPortMappingDescription>\(description)</NewPortMappingDescription>
        <NewLeaseDuration>\(lifetimeSeconds)</NewLeaseDuration>
        </u:AddPortMapping>
        </s:Body>
        </s:Envelope>
        """
    }

    static func buildUPnPDeletePortMappingSOAP(
        serviceType: String,
        protocolKind: RouterPortProtocol,
        externalPort: UInt16
    ) -> String {
        """
        <?xml version="1.0"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
        <s:Body>
        <u:DeletePortMapping xmlns:u="\(serviceType)">
        <NewRemoteHost></NewRemoteHost>
        <NewExternalPort>\(externalPort)</NewExternalPort>
        <NewProtocol>\(protocolKind.rawValue)</NewProtocol>
        </u:DeletePortMapping>
        </s:Body>
        </s:Envelope>
        """
    }

    // MARK: - Live best-effort mapping & probing

    static func map(
        port: UInt16,
        protocolKind: RouterPortProtocol,
        lifetimeSeconds: UInt32 = 3600
    ) async -> RouterPortMappingLease? {
        guard port > 0 else { return nil }
        return await Task.detached(priority: .utility) {
            if let gateway = defaultIPv4Gateway(), isPrivateLANIPv4(gateway),
               let lease = mapViaNatPmp(
                   gatewayIP: gateway,
                   port: port,
                   protocolKind: protocolKind,
                   lifetimeSeconds: lifetimeSeconds
               ) {
                return lease
            }
            if let localIP = localLANIPv4(), isPrivateLANIPv4(localIP) {
                return mapViaUPnP(
                    port: port,
                    protocolKind: protocolKind,
                    internalClient: localIP,
                    lifetimeSeconds: lifetimeSeconds
                )
            }
            return nil
        }.value
    }

    static func release(_ lease: RouterPortMappingLease) async {
        await Task.detached(priority: .utility) {
            switch lease.kind {
            case .natPmp:
                guard isPrivateLANIPv4(lease.gatewayIP) else { return }
                let packet = buildNatPmpMappingPacket(
                    protocolKind: lease.protocolKind,
                    internalPort: lease.internalPort,
                    externalPort: 0,
                    lifetimeSeconds: 0
                )
                _ = sendUDPAndReceive(host: lease.gatewayIP, port: natPmpPort, payload: packet, timeoutMs: 400)
            case .upnpIgd:
                guard let controlURL = lease.upnpControlURL,
                      let serviceType = lease.upnpServiceType,
                      let host = controlURL.host,
                      isPrivateLANIPv4(host) else {
                    return
                }
                let soap = buildUPnPDeletePortMappingSOAP(
                    serviceType: serviceType,
                    protocolKind: lease.protocolKind,
                    externalPort: lease.externalPort
                )
                _ = sendSyncSOAP(
                    controlURL: controlURL,
                    soapAction: "\(serviceType)#DeletePortMapping",
                    body: soap,
                    timeoutSeconds: 2.0
                )
            }
        }.value
    }

    static func probeRouter() async -> RouterPortMappingKind? {
        await Task.detached(priority: .utility) {
            if let gateway = defaultIPv4Gateway(), isPrivateLANIPv4(gateway) {
                let req = Data([0, 0]) // NAT-PMP external IP request
                if let resp = sendUDPAndReceive(host: gateway, port: natPmpPort, payload: req, timeoutMs: 500),
                   resp.count >= 12, resp[0] == 0, resp[1] == 128 {
                    return .natPmp
                }
            }
            if discoverUPnPControlInfo(timeoutMs: 1200) != nil {
                return .upnpIgd
            }
            return nil
        }.value
    }

    private static func mapViaNatPmp(
        gatewayIP: String,
        port: UInt16,
        protocolKind: RouterPortProtocol,
        lifetimeSeconds: UInt32
    ) -> RouterPortMappingLease? {
        let packet = buildNatPmpMappingPacket(
            protocolKind: protocolKind,
            internalPort: port,
            externalPort: port,
            lifetimeSeconds: lifetimeSeconds
        )
        guard let resp = sendUDPAndReceive(host: gatewayIP, port: natPmpPort, payload: packet, timeoutMs: 600),
              let parsed = parseNatPmpMappingResponse(resp),
              parsed.resultCode == 0,
              parsed.externalPort > 0 else {
            return nil
        }
        return RouterPortMappingLease(
            kind: .natPmp,
            protocolKind: protocolKind,
            internalPort: port,
            externalPort: parsed.externalPort,
            gatewayIP: gatewayIP,
            upnpControlURL: nil,
            upnpServiceType: nil
        )
    }

    private static func mapViaUPnP(
        port: UInt16,
        protocolKind: RouterPortProtocol,
        internalClient: String,
        lifetimeSeconds: UInt32
    ) -> RouterPortMappingLease? {
        guard let info = discoverUPnPControlInfo(timeoutMs: 1500),
              let host = info.controlURL.host,
              isPrivateLANIPv4(host) else {
            return nil
        }
        let soap = buildUPnPAddPortMappingSOAP(
            serviceType: info.serviceType,
            protocolKind: protocolKind,
            externalPort: port,
            internalPort: port,
            internalClient: internalClient,
            lifetimeSeconds: lifetimeSeconds
        )
        let ok = sendSyncSOAP(
            controlURL: info.controlURL,
            soapAction: "\(info.serviceType)#AddPortMapping",
            body: soap,
            timeoutSeconds: 2.5
        )
        guard ok else { return nil }
        return RouterPortMappingLease(
            kind: .upnpIgd,
            protocolKind: protocolKind,
            internalPort: port,
            externalPort: port,
            gatewayIP: host,
            upnpControlURL: info.controlURL,
            upnpServiceType: info.serviceType
        )
    }

    private static func discoverUPnPControlInfo(timeoutMs: Int) -> (controlURL: URL, serviceType: String)? {
        let searchTarget = "urn:schemas-upnp-org:device:InternetGatewayDevice:1"
        let request = [
            "M-SEARCH * HTTP/1.1",
            "HOST: \(ssdpMulticastIP):\(ssdpPort)",
            "MAN: \"ssdp:discover\"",
            "MX: 1",
            "ST: \(searchTarget)",
            "",
            ""
        ].joined(separator: "\r\n")

        guard let respData = sendUDPAndReceive(
            host: ssdpMulticastIP,
            port: ssdpPort,
            payload: Data(request.utf8),
            timeoutMs: timeoutMs
        ),
              let respText = String(data: respData, encoding: .utf8) else {
            return nil
        }

        let headers = parseSSDPHeaders(respText)
        guard let locationStr = headers["location"],
              let locationURL = URL(string: locationStr),
              locationURL.scheme?.lowercased() == "http",
              let host = locationURL.host,
              isPrivateLANIPv4(host),
              let xmlData = fetchSyncHTTP(url: locationURL, timeoutSeconds: 2.0),
              let xml = String(data: xmlData, encoding: .utf8) else {
            return nil
        }
        return extractUPnPControlInfo(xml: xml, baseURL: locationURL)
    }

    private static func fetchSyncHTTP(url: URL, timeoutSeconds: TimeInterval) -> Data? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds
        config.connectionProxyDictionary = [:]
        config.httpCookieStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let semaphore = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var data: Data? }
        let box = Box()
        var req = URLRequest(url: url)
        req.timeoutInterval = timeoutSeconds
        session.dataTask(with: req) { data, response, _ in
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
               let data, data.count <= 256 * 1024 {
                box.data = data
            }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + timeoutSeconds + 0.5)
        return box.data
    }

    private static func sendSyncSOAP(
        controlURL: URL,
        soapAction: String,
        body: String,
        timeoutSeconds: TimeInterval
    ) -> Bool {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = timeoutSeconds
        config.connectionProxyDictionary = [:]
        config.httpCookieStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let semaphore = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var ok = false }
        let box = Box()
        var req = URLRequest(url: controlURL)
        req.httpMethod = "POST"
        req.httpBody = Data(body.utf8)
        req.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        req.setValue("\"\(soapAction)\"", forHTTPHeaderField: "SOAPACTION")
        req.timeoutInterval = timeoutSeconds

        session.dataTask(with: req) { _, response, _ in
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                box.ok = true
            }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + timeoutSeconds + 0.5)
        return box.ok
    }

    private static func defaultIPv4Gateway() -> String? {
        // Read macOS IPv4 routing table via sysctl (CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_GATEWAY)
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_GATEWAY]
        var needed = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &needed, nil, 0) == 0, needed > 0 else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: needed)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &needed, nil, 0) == 0 else {
            return nil
        }

        let headerSize = MemoryLayout<rt_msghdr>.size
        var offset = 0
        while offset + headerSize <= needed {
            let msgLen = buffer.withUnsafeBytes { ptr -> Int in
                let hdr = ptr.load(fromByteOffset: offset, as: rt_msghdr.self)
                return Int(hdr.rtm_msglen)
            }
            guard msgLen >= headerSize, offset + msgLen <= needed else { break }

            let (addrs, flags) = buffer.withUnsafeBytes { ptr -> (Int32, Int32) in
                let hdr = ptr.load(fromByteOffset: offset, as: rt_msghdr.self)
                return (hdr.rtm_addrs, hdr.rtm_flags)
            }

            if (flags & RTF_GATEWAY) != 0 && (addrs & RTA_DST) != 0 && (addrs & RTA_GATEWAY) != 0 {
                var saOffset = offset + headerSize
                var dstIsDefault = false
                var gatewayCandidate: String?

                for bit in [RTA_DST, RTA_GATEWAY] {
                    guard (addrs & bit) != 0, saOffset + MemoryLayout<sockaddr>.size <= offset + msgLen else {
                        break
                    }
                    let (saLen, saFamily) = buffer.withUnsafeBytes { ptr -> (Int, UInt8) in
                        let sa = ptr.load(fromByteOffset: saOffset, as: sockaddr.self)
                        return (Int(sa.sa_len), sa.sa_family)
                    }
                    let step = saLen > 0 ? ((saLen + 3) & ~3) : MemoryLayout<Int32>.size
                    if saFamily == UInt8(AF_INET), saOffset + MemoryLayout<sockaddr_in>.size <= offset + msgLen {
                        let ip = buffer.withUnsafeBytes { ptr -> String? in
                            let sin = ptr.load(fromByteOffset: saOffset, as: sockaddr_in.self)
                            var addr = sin.sin_addr
                            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                            guard inet_ntop(AF_INET, &addr, &text, socklen_t(INET_ADDRSTRLEN)) != nil else {
                                return nil
                            }
                            return String(cString: text)
                        }
                        if bit == RTA_DST && ip == "0.0.0.0" {
                            dstIsDefault = true
                        } else if bit == RTA_GATEWAY {
                            gatewayCandidate = ip
                        }
                    }
                    saOffset += step
                }

                if dstIsDefault, let gatewayCandidate, isPrivateLANIPv4(gatewayCandidate) {
                    return gatewayCandidate
                }
            }
            offset += msgLen
        }
        return nil
    }

    private static func localLANIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback,
               let addrPtr = current.pointee.ifa_addr,
               addrPtr.pointee.sa_family == UInt8(AF_INET) {
                var sin = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    let ip = String(cString: buf)
                    if isPrivateLANIPv4(ip) {
                        return ip
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return nil
    }

    fileprivate static func sendUDPAndReceive(
        host: String,
        port: UInt16,
        payload: Data,
        timeoutMs: Int
    ) -> Data? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_DGRAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else {
            return nil
        }
        defer { freeaddrinfo(res) }

        var infoPtr: UnsafeMutablePointer<addrinfo>? = first
        while let info = infoPtr {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                defer { close(fd) }
                var tv = timeval(
                    tv_sec: timeoutMs / 1000,
                    tv_usec: Int32((timeoutMs % 1000) * 1000)
                )
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

                let sent = payload.withUnsafeBytes { raw in
                    sendto(fd, raw.baseAddress, raw.count, 0, info.pointee.ai_addr, info.pointee.ai_addrlen)
                }
                if sent == payload.count {
                    var buffer = [UInt8](repeating: 0, count: 4096)
                    let received = recvfrom(fd, &buffer, buffer.count, 0, nil, nil)
                    if received > 0 {
                        return Data(buffer.prefix(received))
                    }
                }
            }
            infoPtr = info.pointee.ai_next
        }
        return nil
    }

    private static func appendUInt16BE(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

// MARK: - STUN & P2P Connectivity Diagnostics

struct P2PConnectivityDiagnosticReport: Sendable, Equatable {
    let primaryStunServer: String
    let primaryStunMapped: String?
    let backupStunChecked: Bool
    let backupStunServer: String?
    let backupStunMapped: String?
    let routerChecked: Bool
    let routerKind: RouterPortMappingKind?

    var primaryStunOK: Bool { primaryStunMapped != nil }
    var backupStunOK: Bool { backupStunMapped != nil }
}

enum P2PConnectivityProbe {
    static let stunMagicCookie: UInt32 = 0x2112A442

    static func buildStunBindingRequest(transactionID: Data) -> Data {
        var tx = transactionID.prefix(12)
        if tx.count < 12 {
            tx.append(contentsOf: [UInt8](repeating: 0, count: 12 - tx.count))
        }
        var data = Data(capacity: 20)
        data.append(contentsOf: [0x00, 0x01]) // Binding Request
        data.append(contentsOf: [0x00, 0x00]) // Message Length = 0
        data.append(contentsOf: [0x21, 0x12, 0xA4, 0x42]) // Magic Cookie
        data.append(contentsOf: tx)
        return data
    }

    static func parseStunXorMappedAddress(response: Data, expectedTransactionID: Data) -> String? {
        guard response.count >= 20, expectedTransactionID.count == 12 else { return nil }
        let bytes = [UInt8](response)
        let msgType = (UInt16(bytes[0]) << 8) | UInt16(bytes[1])
        let msgLen = Int((UInt16(bytes[2]) << 8) | UInt16(bytes[3]))
        let cookie = (UInt32(bytes[4]) << 24)
            | (UInt32(bytes[5]) << 16)
            | (UInt32(bytes[6]) << 8)
            | UInt32(bytes[7])
        guard msgType == 0x0101, cookie == stunMagicCookie, 20 + msgLen <= bytes.count else {
            return nil
        }
        guard Data(bytes[8..<20]) == expectedTransactionID else {
            return nil
        }

        let cookieBytes: [UInt8] = [0x21, 0x12, 0xA4, 0x42]
        let txBytes = [UInt8](expectedTransactionID)
        var offset = 20
        let end = 20 + msgLen
        while offset + 4 <= end {
            let attrType = (UInt16(bytes[offset]) << 8) | UInt16(bytes[offset + 1])
            let attrLen = Int((UInt16(bytes[offset + 2]) << 8) | UInt16(bytes[offset + 3]))
            let valStart = offset + 4
            let valEnd = valStart + attrLen
            guard valEnd <= end else { break }

            if attrType == 0x0020 && attrLen >= 8 { // XOR-MAPPED-ADDRESS
                let family = bytes[valStart + 1]
                let xPort = (UInt16(bytes[valStart + 2]) << 8) | UInt16(bytes[valStart + 3])
                let port = xPort ^ UInt16(stunMagicCookie >> 16)
                if family == 0x01 && attrLen >= 8 {
                    let o0 = bytes[valStart + 4] ^ cookieBytes[0]
                    let o1 = bytes[valStart + 5] ^ cookieBytes[1]
                    let o2 = bytes[valStart + 6] ^ cookieBytes[2]
                    let o3 = bytes[valStart + 7] ^ cookieBytes[3]
                    return "\(o0).\(o1).\(o2).\(o3):\(port)"
                } else if family == 0x02 && attrLen >= 20 {
                    var addrBytes = [UInt8](repeating: 0, count: 16)
                    let mask = cookieBytes + txBytes
                    for i in 0..<16 {
                        addrBytes[i] = bytes[valStart + 4 + i] ^ mask[i]
                    }
                    var v6 = in6_addr()
                    _ = withUnsafeMutableBytes(of: &v6) { dst in
                        addrBytes.withUnsafeBytes { src in
                            memcpy(dst.baseAddress!, src.baseAddress!, 16)
                        }
                    }
                    var text = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                    if inet_ntop(AF_INET6, &v6, &text, socklen_t(INET6_ADDRSTRLEN)) != nil {
                        return "[\(String(cString: text))]:\(port)"
                    }
                }
            }
            offset = valStart + ((attrLen + 3) & ~3)
        }
        return nil
    }

    static func probeStun(url: String, timeoutSeconds: Double = 2.5) async -> String? {
        guard P2PIceServerPolicy.isValidStunURL(url),
              let (host, port) = parseHostPort(url) else {
            return nil
        }
        return await Task.detached(priority: .utility) {
            var tx = [UInt8](repeating: 0, count: 12)
            _ = SecRandomCopyBytes(kSecRandomDefault, tx.count, &tx)
            let txData = Data(tx)
            let packet = buildStunBindingRequest(transactionID: txData)
            guard let response = RouterPortMapper.sendUDPAndReceive(
                host: host,
                port: port,
                payload: packet,
                timeoutMs: max(500, Int(timeoutSeconds * 1000))
            ) else {
                return nil
            }
            return parseStunXorMappedAddress(response: response, expectedTransactionID: txData)
        }.value
    }

    static func runDiagnostic(settings: P2PConnectivitySettings) async -> P2PConnectivityDiagnosticReport {
        let primaryURL = P2PShareConstants.defaultStunServers[0]
        async let primaryResult = probeStun(url: primaryURL)

        let backupURL = settings.enableExtraStunServers ? P2PConnectivitySettings.backupStunServers.first : nil
        async let backupResult: String? = backupURL != nil ? probeStun(url: backupURL!) : nil

        async let routerResult: RouterPortMappingKind? = settings.enablePortMapping
            ? RouterPortMapper.probeRouter()
            : nil

        return await P2PConnectivityDiagnosticReport(
            primaryStunServer: primaryURL,
            primaryStunMapped: primaryResult,
            backupStunChecked: backupURL != nil,
            backupStunServer: backupURL,
            backupStunMapped: backupResult,
            routerChecked: settings.enablePortMapping,
            routerKind: routerResult
        )
    }

    private static func parseHostPort(_ stunURL: String) -> (String, UInt16)? {
        let rest = String(stunURL.trimmingCharacters(in: .whitespacesAndNewlines).dropFirst(5))
        if rest.hasPrefix("[") {
            guard let closeIdx = rest.firstIndex(of: "]") else { return nil }
            let host = String(rest[rest.index(after: rest.startIndex)..<closeIdx])
            let after = rest[rest.index(after: closeIdx)...]
            if after.isEmpty { return (host, 3478) }
            guard after.hasPrefix(":"), let port = UInt16(after.dropFirst()), port > 0 else { return nil }
            return (host, port)
        }
        let parts = rest.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard !parts.isEmpty, !parts[0].isEmpty else { return nil }
        let host = String(parts[0])
        if parts.count == 1 { return (host, 3478) }
        guard let port = UInt16(parts[1]), port > 0 else { return nil }
        return (host, port)
    }
}
