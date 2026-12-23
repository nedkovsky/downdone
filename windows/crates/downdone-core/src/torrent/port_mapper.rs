//! Best-effort temporary router port mapping (NAT-PMP RFC 6886 & UPnP IGD)
//! and RFC 5389 STUN Binding connectivity diagnostics.
//!
//! Strictly enforces RFC1918 LAN-only IPv4 targets for router discovery and
//! SOAP control URLs to prevent SSRF. Uses only `std::net` and `tokio::net`.

use std::io::{Read, Write};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, TcpStream, ToSocketAddrs, UdpSocket};
use std::time::Duration;

const NAT_PMP_PORT: u16 = 5351;
const SSDP_MULTICAST_ADDR: &str = "239.255.255.250:1900";
const STUN_MAGIC_COOKIE: u32 = 0x2112_A442;

const SUPPORTED_UPNP_SERVICES: &[&str] = &[
    "urn:schemas-upnp-org:service:WANIPConnection:2",
    "urn:schemas-upnp-org:service:WANIPConnection:1",
    "urn:schemas-upnp-org:service:WANPPPConnection:1",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PortProtocol {
    Udp,
    Tcp,
}

impl PortProtocol {
    fn as_str(self) -> &'static str {
        match self {
            Self::Udp => "UDP",
            Self::Tcp => "TCP",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PortMappingKind {
    NatPmp,
    UpnpIgd,
}

impl PortMappingKind {
    pub fn label(self) -> &'static str {
        match self {
            Self::NatPmp => "NAT-PMP",
            Self::UpnpIgd => "UPnP IGD",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PortMappingLease {
    pub kind: PortMappingKind,
    pub protocol: PortProtocol,
    pub internal_port: u16,
    pub external_port: u16,
    pub gateway_ip: Ipv4Addr,
    pub control_path: Option<String>,
    pub control_port: Option<u16>,
    pub service_type: Option<String>,
}

impl PortMappingLease {
    pub async fn release(self) {
        let _ = tokio::task::spawn_blocking(move || release_sync(&self)).await;
    }
}

/// Strictly accepts ONLY RFC1918 private LAN IPv4 addresses.
pub fn is_private_lan_ipv4(ip: Ipv4Addr) -> bool {
    let o = ip.octets();
    o[0] == 10 || (o[0] == 172 && (16..=31).contains(&o[1])) || (o[0] == 192 && o[1] == 168)
}

pub fn build_nat_pmp_mapping_packet(
    protocol: PortProtocol,
    internal_port: u16,
    external_port: u16,
    lifetime_secs: u32,
) -> [u8; 12] {
    let opcode = match protocol {
        PortProtocol::Udp => 1,
        PortProtocol::Tcp => 2,
    };
    let mut out = [0u8; 12];
    out[0] = 0; // version
    out[1] = opcode;
    out[4..6].copy_from_slice(&internal_port.to_be_bytes());
    out[6..8].copy_from_slice(&external_port.to_be_bytes());
    out[8..12].copy_from_slice(&lifetime_secs.to_be_bytes());
    out
}

pub fn parse_nat_pmp_mapping_response(bytes: &[u8]) -> Option<(u16, u16, u16, u32)> {
    if bytes.len() < 16 || bytes[0] != 0 || (bytes[1] != 129 && bytes[1] != 130) {
        return None;
    }
    let result_code = u16::from_be_bytes([bytes[2], bytes[3]]);
    let internal_port = u16::from_be_bytes([bytes[8], bytes[9]]);
    let external_port = u16::from_be_bytes([bytes[10], bytes[11]]);
    let lifetime = u32::from_be_bytes([bytes[12], bytes[13], bytes[14], bytes[15]]);
    Some((result_code, internal_port, external_port, lifetime))
}

pub fn parse_ssdp_location(raw: &str) -> Option<(Ipv4Addr, u16, String)> {
    let mut location = None;
    for line in raw.lines() {
        if let Some((k, v)) = line.split_once(':') {
            if k.trim().eq_ignore_ascii_case("location") {
                location = Some(v.trim());
                break;
            }
        }
    }
    let url = location?;
    let rest = url.strip_prefix("http://")?;
    let (host_port, path) = match rest.find('/') {
        Some(idx) => (&rest[..idx], &rest[idx..]),
        None => (rest, "/"),
    };
    if host_port.contains('@') {
        return None;
    }
    let (host_str, port) = match host_port.split_once(':') {
        Some((h, p)) => (h, p.parse::<u16>().ok()?),
        None => (host_port, 80),
    };
    let ip: Ipv4Addr = host_str.parse().ok()?;
    if !is_private_lan_ipv4(ip) || port == 0 {
        return None;
    }
    Some((ip, port, path.to_string()))
}

pub fn extract_upnp_control_info(
    xml: &str,
    base_ip: Ipv4Addr,
    base_port: u16,
) -> Option<(Ipv4Addr, u16, String, String)> {
    if !is_private_lan_ipv4(base_ip) {
        return None;
    }
    for &service_type in SUPPORTED_UPNP_SERVICES {
        let mut cursor = 0;
        while let Some(rel) = xml[cursor..].find(service_type) {
            let start = cursor + rel + service_type.len();
            cursor = start;
            let tail = &xml[start..];
            let end = tail.to_ascii_lowercase().find("</service>").unwrap_or(tail.len());
            let block = &tail[..end];
            let lower = block.to_ascii_lowercase();
            let Some(open) = lower.find("<controlurl>") else {
                continue;
            };
            let val_start = open + "<controlurl>".len();
            let Some(close_rel) = lower[val_start..].find("</controlurl>") else {
                continue;
            };
            let raw_ctrl = block[val_start..val_start + close_rel].trim();
            if raw_ctrl.starts_with("http://") {
                if let Some((ip, port, path)) = parse_ssdp_location(&format!("LOCATION: {raw_ctrl}\r\n")) {
                    return Some((ip, port, path, service_type.to_string()));
                }
            } else if raw_ctrl.starts_with('/') && !raw_ctrl.starts_with("//") {
                return Some((base_ip, base_port, raw_ctrl.to_string(), service_type.to_string()));
            }
        }
    }
    None
}

pub fn build_stun_binding_request(tx_id: [u8; 12]) -> [u8; 20] {
    let mut out = [0u8; 20];
    out[0..2].copy_from_slice(&0x0001u16.to_be_bytes());
    out[2..4].copy_from_slice(&0u16.to_be_bytes());
    out[4..8].copy_from_slice(&STUN_MAGIC_COOKIE.to_be_bytes());
    out[8..20].copy_from_slice(&tx_id);
    out
}

pub fn parse_stun_xor_mapped_address(response: &[u8], expected_tx_id: [u8; 12]) -> Option<String> {
    if response.len() < 20 {
        return None;
    }
    let msg_type = u16::from_be_bytes([response[0], response[1]]);
    let msg_len = u16::from_be_bytes([response[2], response[3]]) as usize;
    let cookie = u32::from_be_bytes([response[4], response[5], response[6], response[7]]);
    if msg_type != 0x0101 || cookie != STUN_MAGIC_COOKIE || 20 + msg_len > response.len() {
        return None;
    }
    if response[8..20] != expected_tx_id {
        return None;
    }

    let cookie_bytes = STUN_MAGIC_COOKIE.to_be_bytes();
    let mut offset = 20;
    let end = 20 + msg_len;
    while offset + 4 <= end {
        let attr_type = u16::from_be_bytes([response[offset], response[offset + 1]]);
        let attr_len = u16::from_be_bytes([response[offset + 2], response[offset + 3]]) as usize;
        let val_start = offset + 4;
        let val_end = val_start + attr_len;
        if val_end > end {
            break;
        }
        if attr_type == 0x0020 && attr_len >= 8 {
            let family = response[val_start + 1];
            let x_port = u16::from_be_bytes([response[val_start + 2], response[val_start + 3]]);
            let port = x_port ^ (STUN_MAGIC_COOKIE >> 16) as u16;
            if family == 0x01 && attr_len >= 8 {
                let ip = Ipv4Addr::new(
                    response[val_start + 4] ^ cookie_bytes[0],
                    response[val_start + 5] ^ cookie_bytes[1],
                    response[val_start + 6] ^ cookie_bytes[2],
                    response[val_start + 7] ^ cookie_bytes[3],
                );
                return Some(format!("{ip}:{port}"));
            } else if family == 0x02 && attr_len >= 20 {
                let mut mask = [0u8; 16];
                mask[0..4].copy_from_slice(&cookie_bytes);
                mask[4..16].copy_from_slice(&expected_tx_id);
                let mut addr = [0u8; 16];
                for i in 0..16 {
                    addr[i] = response[val_start + 4 + i] ^ mask[i];
                }
                let ip = Ipv6Addr::from(addr);
                return Some(format!("[{ip}]:{port}"));
            }
        }
        offset = val_start + ((attr_len + 3) & !3);
    }
    None
}

pub async fn map_port(port: u16, protocol: PortProtocol, lifetime_secs: u32) -> Option<PortMappingLease> {
    if port == 0 {
        return None;
    }
    tokio::task::spawn_blocking(move || {
        let local_ip = detect_local_lan_ipv4()?;
        let gateway_guess = Ipv4Addr::new(local_ip.octets()[0], local_ip.octets()[1], local_ip.octets()[2], 1);
        if is_private_lan_ipv4(gateway_guess) {
            if let Some(lease) = map_via_nat_pmp(gateway_guess, port, protocol, lifetime_secs) {
                return Some(lease);
            }
        }
        map_via_upnp(local_ip, port, protocol, lifetime_secs)
    })
    .await
    .ok()
    .flatten()
}

pub async fn probe_router() -> Option<PortMappingKind> {
    tokio::task::spawn_blocking(|| {
        if let Some(local_ip) = detect_local_lan_ipv4() {
            let gateway_guess = Ipv4Addr::new(local_ip.octets()[0], local_ip.octets()[1], local_ip.octets()[2], 1);
            if is_private_lan_ipv4(gateway_guess) {
                if let Some(resp) = udp_roundtrip(&SocketAddr::new(IpAddr::V4(gateway_guess), NAT_PMP_PORT), &[0, 0], Duration::from_millis(500)) {
                    if resp.len() >= 12 && resp[0] == 0 && resp[1] == 128 {
                        return Some(PortMappingKind::NatPmp);
                    }
                }
            }
        }
        if discover_upnp_control(Duration::from_millis(1200)).is_some() {
            return Some(PortMappingKind::UpnpIgd);
        }
        None
    })
    .await
    .ok()
    .flatten()
}

pub async fn probe_stun(stun_url: &str, timeout: Duration) -> Option<String> {
    let stripped = stun_url.trim().strip_prefix("stun:")?;
    let host_port = if stripped.contains(':') {
        stripped.to_string()
    } else {
        format!("{stripped}:3478")
    };
    tokio::task::spawn_blocking(move || {
        let addrs: Vec<SocketAddr> = host_port.to_socket_addrs().ok()?.collect();
        let tx_id: [u8; 12] = uuid::Uuid::new_v4().as_bytes()[..12].try_into().ok()?;
        let packet = build_stun_binding_request(tx_id);
        for addr in addrs {
            if let Some(resp) = udp_roundtrip(&addr, &packet, timeout) {
                if let Some(mapped) = parse_stun_xor_mapped_address(&resp, tx_id) {
                    return Some(mapped);
                }
            }
        }
        None
    })
    .await
    .ok()
    .flatten()
}

fn release_sync(lease: &PortMappingLease) {
    match lease.kind {
        PortMappingKind::NatPmp => {
            if !is_private_lan_ipv4(lease.gateway_ip) {
                return;
            }
            let pkt = build_nat_pmp_mapping_packet(lease.protocol, lease.internal_port, 0, 0);
            let target = SocketAddr::new(IpAddr::V4(lease.gateway_ip), NAT_PMP_PORT);
            let _ = udp_roundtrip(&target, &pkt, Duration::from_millis(400));
        }
        PortMappingKind::UpnpIgd => {
            let (Some(ref path), Some(port), Some(ref svc)) =
                (&lease.control_path, lease.control_port, &lease.service_type)
            else {
                return;
            };
            if !is_private_lan_ipv4(lease.gateway_ip) {
                return;
            }
            let body = format!(
                "<?xml version=\"1.0\"?>\
                <s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">\
                <s:Body><u:DeletePortMapping xmlns:u=\"{svc}\">\
                <NewRemoteHost></NewRemoteHost>\
                <NewExternalPort>{}</NewExternalPort>\
                <NewProtocol>{}</NewProtocol>\
                </u:DeletePortMapping></s:Body></s:Envelope>",
                lease.external_port,
                lease.protocol.as_str()
            );
            let _ = http_soap_post(lease.gateway_ip, port, path, &format!("{svc}#DeletePortMapping"), &body);
        }
    }
}

fn map_via_nat_pmp(
    gateway_ip: Ipv4Addr,
    port: u16,
    protocol: PortProtocol,
    lifetime_secs: u32,
) -> Option<PortMappingLease> {
    let pkt = build_nat_pmp_mapping_packet(protocol, port, port, lifetime_secs);
    let target = SocketAddr::new(IpAddr::V4(gateway_ip), NAT_PMP_PORT);
    let resp = udp_roundtrip(&target, &pkt, Duration::from_millis(600))?;
    let (result_code, _internal, external, _lifetime) = parse_nat_pmp_mapping_response(&resp)?;
    if result_code != 0 || external == 0 {
        return None;
    }
    Some(PortMappingLease {
        kind: PortMappingKind::NatPmp,
        protocol,
        internal_port: port,
        external_port: external,
        gateway_ip,
        control_path: None,
        control_port: None,
        service_type: None,
    })
}

fn map_via_upnp(
    local_ip: Ipv4Addr,
    port: u16,
    protocol: PortProtocol,
    lifetime_secs: u32,
) -> Option<PortMappingLease> {
    let (ip, ctrl_port, ctrl_path, svc) = discover_upnp_control(Duration::from_millis(1500))?;
    if !is_private_lan_ipv4(ip) {
        return None;
    }
    let body = format!(
        "<?xml version=\"1.0\"?>\
        <s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\">\
        <s:Body><u:AddPortMapping xmlns:u=\"{svc}\">\
        <NewRemoteHost></NewRemoteHost>\
        <NewExternalPort>{port}</NewExternalPort>\
        <NewProtocol>{}</NewProtocol>\
        <NewInternalPort>{port}</NewInternalPort>\
        <NewInternalClient>{local_ip}</NewInternalClient>\
        <NewEnabled>1</NewEnabled>\
        <NewPortMappingDescription>DownDone P2P</NewPortMappingDescription>\
        <NewLeaseDuration>{lifetime_secs}</NewLeaseDuration>\
        </u:AddPortMapping></s:Body></s:Envelope>",
        protocol.as_str()
    );
    if http_soap_post(ip, ctrl_port, &ctrl_path, &format!("{svc}#AddPortMapping"), &body) {
        Some(PortMappingLease {
            kind: PortMappingKind::UpnpIgd,
            protocol,
            internal_port: port,
            external_port: port,
            gateway_ip: ip,
            control_path: Some(ctrl_path),
            control_port: Some(ctrl_port),
            service_type: Some(svc),
        })
    } else {
        None
    }
}

fn discover_upnp_control(timeout: Duration) -> Option<(Ipv4Addr, u16, String, String)> {
    let req = format!(
        "M-SEARCH * HTTP/1.1\r\nHOST: {SSDP_MULTICAST_ADDR}\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n\r\n"
    );
    let addr: SocketAddr = SSDP_MULTICAST_ADDR.parse().ok()?;
    let resp = udp_roundtrip(&addr, req.as_bytes(), timeout)?;
    let text = String::from_utf8_lossy(&resp);
    let (ip, port, path) = parse_ssdp_location(&text)?;
    let xml = http_get_local(ip, port, &path)?;
    extract_upnp_control_info(&xml, ip, port)
}

fn detect_local_lan_ipv4() -> Option<Ipv4Addr> {
    let sock = UdpSocket::bind("0.0.0.0:0").ok()?;
    // UDP connect selects the OS default outbound interface without sending any packet.
    sock.connect("192.0.2.1:9").ok()?;
    match sock.local_addr().ok()?.ip() {
        IpAddr::V4(v4) if is_private_lan_ipv4(v4) => Some(v4),
        _ => None,
    }
}

fn udp_roundtrip(target: &SocketAddr, payload: &[u8], timeout: Duration) -> Option<Vec<u8>> {
    let bind_addr = if target.is_ipv6() { "[::]:0" } else { "0.0.0.0:0" };
    let sock = UdpSocket::bind(bind_addr).ok()?;
    sock.set_read_timeout(Some(timeout)).ok()?;
    sock.send_to(payload, target).ok()?;
    let mut buf = vec![0u8; 4096];
    let (n, _) = sock.recv_from(&mut buf).ok()?;
    buf.truncate(n);
    Some(buf)
}

fn http_get_local(ip: Ipv4Addr, port: u16, path: &str) -> Option<String> {
    if !is_private_lan_ipv4(ip) {
        return None;
    }
    let addr = SocketAddr::new(IpAddr::V4(ip), port);
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_secs(2)).ok()?;
    stream.set_read_timeout(Some(Duration::from_secs(2))).ok()?;
    let req = format!("GET {path} HTTP/1.1\r\nHost: {ip}:{port}\r\nConnection: close\r\n\r\n");
    stream.write_all(req.as_bytes()).ok()?;
    let mut buf = Vec::new();
    let _ = stream.take(256 * 1024).read_to_end(&mut buf);
    let text = String::from_utf8_lossy(&buf).into_owned();
    let (head, body) = text.split_once("\r\n\r\n")?;
    let status_line = head.lines().next()?;
    if status_line.contains(" 200 ") || status_line.ends_with(" 200") {
        Some(body.to_string())
    } else {
        None
    }
}

fn http_soap_post(ip: Ipv4Addr, port: u16, path: &str, soap_action: &str, body: &str) -> bool {
    if !is_private_lan_ipv4(ip) {
        return false;
    }
    let addr = SocketAddr::new(IpAddr::V4(ip), port);
    let Ok(mut stream) = TcpStream::connect_timeout(&addr, Duration::from_secs(2)) else {
        return false;
    };
    let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
    let req = format!(
        "POST {path} HTTP/1.1\r\nHost: {ip}:{port}\r\nContent-Type: text/xml; charset=\"utf-8\"\r\nSOAPACTION: \"{soap_action}\"\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    if stream.write_all(req.as_bytes()).is_err() {
        return false;
    }
    let mut buf = [0u8; 512];
    let Ok(n) = stream.read(&mut buf) else {
        return false;
    };
    let resp = String::from_utf8_lossy(&buf[..n]);
    resp.lines()
        .next()
        .is_some_and(|line| line.contains(" 200 ") || line.ends_with(" 200"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rfc1918_filter_rejects_non_lan() {
        assert!(is_private_lan_ipv4(Ipv4Addr::new(192, 168, 1, 1)));
        assert!(is_private_lan_ipv4(Ipv4Addr::new(10, 0, 0, 1)));
        assert!(is_private_lan_ipv4(Ipv4Addr::new(172, 16, 5, 4)));
        assert!(!is_private_lan_ipv4(Ipv4Addr::new(127, 0, 0, 1)));
        assert!(!is_private_lan_ipv4(Ipv4Addr::new(169, 254, 169, 254)));
        assert!(!is_private_lan_ipv4(Ipv4Addr::new(8, 8, 8, 8)));
        assert!(!is_private_lan_ipv4(Ipv4Addr::new(100, 64, 0, 1)));
    }

    #[test]
    fn nat_pmp_packet_and_response() {
        let pkt = build_nat_pmp_mapping_packet(PortProtocol::Tcp, 51413, 51413, 3600);
        assert_eq!(pkt[0], 0);
        assert_eq!(pkt[1], 2);
        assert_eq!(u16::from_be_bytes([pkt[4], pkt[5]]), 51413);
        assert_eq!(u32::from_be_bytes([pkt[8], pkt[9], pkt[10], pkt[11]]), 3600);

        let mut resp = [0u8; 16];
        resp[0] = 0;
        resp[1] = 130;
        resp[8..10].copy_from_slice(&51413u16.to_be_bytes());
        resp[10..12].copy_from_slice(&51414u16.to_be_bytes());
        resp[12..16].copy_from_slice(&3600u32.to_be_bytes());
        assert_eq!(
            parse_nat_pmp_mapping_response(&resp),
            Some((0, 51413, 51414, 3600))
        );
    }

    #[test]
    fn upnp_control_url_enforces_lan() {
        let xml = "<service><serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType><controlURL>/ctl/IPConn</controlURL></service>";
        let ok = extract_upnp_control_info(xml, Ipv4Addr::new(192, 168, 0, 1), 5000);
        assert_eq!(
            ok,
            Some((
                Ipv4Addr::new(192, 168, 0, 1),
                5000,
                "/ctl/IPConn".to_string(),
                "urn:schemas-upnp-org:service:WANIPConnection:1".to_string()
            ))
        );
        let evil = "<service><serviceType>urn:schemas-upnp-org:service:WANIPConnection:1</serviceType><controlURL>http://127.0.0.1:8080/evil</controlURL></service>";
        assert_eq!(extract_upnp_control_info(evil, Ipv4Addr::new(192, 168, 0, 1), 5000), None);
    }

    #[test]
    fn stun_xor_mapped_ipv4_roundtrip() {
        let tx = [1u8, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12];
        let req = build_stun_binding_request(tx);
        assert_eq!(req.len(), 20);
        assert_eq!(&req[4..8], &STUN_MAGIC_COOKIE.to_be_bytes());

        let cookie = STUN_MAGIC_COOKIE.to_be_bytes();
        let mut resp = vec![0u8; 32];
        resp[0..2].copy_from_slice(&0x0101u16.to_be_bytes());
        resp[2..4].copy_from_slice(&12u16.to_be_bytes());
        resp[4..8].copy_from_slice(&cookie);
        resp[8..20].copy_from_slice(&tx);
        resp[20..22].copy_from_slice(&0x0020u16.to_be_bytes());
        resp[22..24].copy_from_slice(&8u16.to_be_bytes());
        resp[25] = 0x01; // IPv4
        let xport = 51413u16 ^ (STUN_MAGIC_COOKIE >> 16) as u16;
        resp[26..28].copy_from_slice(&xport.to_be_bytes());
        resp[28] = 203 ^ cookie[0];
        resp[29] = 0 ^ cookie[1];
        resp[30] = 113 ^ cookie[2];
        resp[31] = 42 ^ cookie[3];
        assert_eq!(
            parse_stun_xor_mapped_address(&resp, tx),
            Some("203.0.113.42:51413".to_string())
        );
    }
}
