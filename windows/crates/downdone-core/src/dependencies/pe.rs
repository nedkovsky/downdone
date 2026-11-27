use std::{
    fs::File,
    io::{self, Read, Seek, SeekFrom},
    path::Path,
};
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PeArch {
    X86_64,
    Arm64,
    X86,
}
impl PeArch {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::X86_64 => "x86_64",
            Self::Arm64 => "arm64",
            Self::X86 => "x86",
        }
    }
}
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostArch {
    X86_64,
    Arm64,
}
impl HostArch {
    pub fn current() -> Self {
        if cfg!(target_arch = "aarch64") {
            Self::Arm64
        } else {
            Self::X86_64
        }
    }
}
fn coff(bytes: &[u8]) -> Vec<PeArch> {
    if bytes.len() < 24 || &bytes[..4] != b"PE\0\0" {
        return vec![];
    }
    let flags = u16::from_le_bytes([bytes[22], bytes[23]]);
    if flags & 2 == 0 || flags & 0x2000 != 0 {
        return vec![];
    }
    match u16::from_le_bytes([bytes[4], bytes[5]]) {
        0x8664 => vec![PeArch::X86_64],
        0xaa64 => vec![PeArch::Arm64],
        0x14c => vec![PeArch::X86],
        _ => vec![],
    }
}
pub fn inspect_pe_bytes(bytes: &[u8]) -> Vec<PeArch> {
    if bytes.len() < 64 || &bytes[..2] != b"MZ" {
        return vec![];
    }
    let offset = u32::from_le_bytes([bytes[60], bytes[61], bytes[62], bytes[63]]) as usize;
    offset
        .checked_add(24)
        .and_then(|end| bytes.get(offset..end))
        .map_or_else(Vec::new, coff)
}
pub fn inspect_pe_file(path: &Path) -> io::Result<Vec<PeArch>> {
    let mut file = File::open(path)?;
    let mut dos = [0u8; 64];
    if let Err(e) = file.read_exact(&mut dos) {
        return if e.kind() == io::ErrorKind::UnexpectedEof {
            Ok(vec![])
        } else {
            Err(e)
        };
    }
    if &dos[..2] != b"MZ" {
        return Ok(vec![]);
    }
    let offset = u32::from_le_bytes([dos[60], dos[61], dos[62], dos[63]]);
    file.seek(SeekFrom::Start(u64::from(offset)))?;
    let mut header = [0u8; 24];
    if let Err(e) = file.read_exact(&mut header) {
        return if e.kind() == io::ErrorKind::UnexpectedEof {
            Ok(vec![])
        } else {
            Err(e)
        };
    }
    Ok(coff(&header))
}
pub fn is_compatible(host: HostArch, detected: &[PeArch]) -> Option<PeArch> {
    match host {
        HostArch::X86_64 => [PeArch::X86_64].as_slice(),
        HostArch::Arm64 => [PeArch::Arm64, PeArch::X86_64].as_slice(),
    }
    .iter()
    .copied()
    .find(|a| detected.contains(a))
}
