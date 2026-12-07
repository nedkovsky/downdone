use std::collections::HashMap;
use std::net::{IpAddr, Ipv4Addr};
use uuid::Uuid;

pub fn forbidden(c: char) -> bool {
    c.is_control()
        || matches!(c, '\u{061c}'|'\u{200e}'|'\u{200f}'|'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}')
}
#[derive(Debug, Clone)]
pub struct Peer {
    pub id: String,
    pub name: String,
    pub os: String,
    pub supports_notes: bool,
    pub notes_revision: Option<String>,
}
pub fn validate_txt(txt: &HashMap<String, String>, local_id: &str) -> Option<Peer> {
    let id = txt.get("id")?;
    let uuid = Uuid::parse_str(id)
        .ok()
        .filter(|u| u.to_string().eq_ignore_ascii_case(id));
    let base64 = (22..=64).contains(&id.len())
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-');
    if txt.get("v")?.as_str() != "1"
        || (uuid.is_none() && !base64)
        || if uuid.is_some() {
            id.eq_ignore_ascii_case(local_id)
        } else {
            id == local_id
        }
    {
        return None;
    }
    let raw_name = txt.get("name")?;
    let name = raw_name.trim();
    let os = txt.get("os")?;
    if name.is_empty()
        || name.len() > 120
        || raw_name.chars().any(forbidden)
        || !matches!(os.as_str(), "macos" | "windows")
    {
        return None;
    }
    let supports_notes = txt.get("notes").is_some_and(|v| v == "1");
    let notes_revision = txt
        .get("nv")
        .filter(|v| (1..=32).contains(&v.len()) && v.bytes().all(|b| b.is_ascii_alphanumeric()))
        .cloned();
    Some(Peer {
        id: id.clone(),
        name: name.to_owned(),
        os: os.clone(),
        supports_notes,
        notes_revision,
    })
}
pub fn interface_priority(name: &str) -> u8 {
    let n = name.to_lowercase();
    if [
        "loopback", "virtual", "vmware", "vbox", "tun", "tap", "docker", "lo",
    ]
    .iter()
    .any(|x| n.starts_with(x))
    {
        0
    } else if ["ethernet", "eth", "enp"].iter().any(|x| n.starts_with(x)) {
        3
    } else if ["wi-fi", "wifi", "wlan", "wl"]
        .iter()
        .any(|x| n.starts_with(x))
    {
        2
    } else {
        1
    }
}
fn normalized(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V6(v) => v.to_ipv4_mapped().map(IpAddr::V4).unwrap_or(ip),
        _ => ip,
    }
}
fn private(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v) => v.is_private() || v.is_link_local(),
        IpAddr::V6(v) => {
            (v.segments()[0] & 0xfe00) == 0xfc00 || (v.segments()[0] & 0xffc0) == 0xfe80
        }
    }
}
fn masked(a: IpAddr, b: IpAddr, mask: IpAddr) -> bool {
    match (a, b, mask) {
        (IpAddr::V4(a), IpAddr::V4(b), IpAddr::V4(m)) => {
            u32::from(a) & u32::from(m) == u32::from(b) & u32::from(m)
        }
        (IpAddr::V6(a), IpAddr::V6(b), IpAddr::V6(m)) => {
            u128::from(a) & u128::from(m) == u128::from(b) & u128::from(m)
        }
        _ => false,
    }
}
pub fn same_subnet(peer: IpAddr) -> std::io::Result<bool> {
    let peer = normalized(peer);
    if !private(peer) {
        return Ok(false);
    }
    for i in if_addrs::get_if_addrs()? {
        let (ip, mask) = match i.addr {
            if_addrs::IfAddr::V4(v) => (IpAddr::V4(v.ip), IpAddr::V4(v.netmask)),
            if_addrs::IfAddr::V6(v) => (IpAddr::V6(v.ip), IpAddr::V6(v.netmask)),
        };
        if private(ip) && masked(peer, ip, mask) {
            return Ok(true);
        }
    }
    Ok(false)
}

#[derive(Clone, Copy)]
pub struct Subnet {
    pub address: Ipv4Addr,
    pub mask: Ipv4Addr,
}

impl Subnet {
    pub fn contains(self, peer: IpAddr) -> bool {
        let IpAddr::V4(peer) = peer else {
            return false;
        };
        (peer.is_private() || peer.is_link_local())
            && peer != self.address
            && peer != Ipv4Addr::from(u32::from(self.address) | !u32::from(self.mask))
            && u32::from(peer) & u32::from(self.mask)
                == u32::from(self.address) & u32::from(self.mask)
    }
}

pub fn local_subnet() -> std::io::Result<Subnet> {
    if_addrs::get_if_addrs()?
        .into_iter()
        .filter_map(|interface| {
            let if_addrs::IfAddr::V4(address) = interface.addr else {
                return None;
            };
            let priority = interface_priority(&interface.name);
            if priority == 0
                || address.netmask.is_unspecified()
                || !(address.ip.is_private() || address.ip.is_link_local())
            {
                return None;
            }
            // Prefer Wi-Fi and the iPhone hotspot over Ethernet or an unidentified adapter.
            let wifi = priority == 2;
            Some((
                (address.ip.is_private(), wifi, priority),
                Subnet {
                    address: address.ip,
                    mask: address.netmask,
                },
            ))
        })
        .max_by_key(|(priority, _)| *priority)
        .map(|(_, subnet)| subnet)
        .ok_or_else(|| {
            std::io::Error::new(
                std::io::ErrorKind::AddrNotAvailable,
                "No local Wi-Fi or Ethernet address found",
            )
        })
}
