//! Strict Bencode encoder and decoder (BEP 3) with depth/size/item limits
//! and exact top-level `info` byte span tracking for BitTorrent v1 info_hash calculation.

use super::TorrentError;
use std::collections::BTreeMap;

pub const MAX_BENCODE_DEPTH: usize = 64;
pub const MAX_BENCODE_BYTES: usize = 32 * 1024 * 1024;
pub const MAX_BENCODE_ITEMS: usize = 500_000;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BencodeValue {
    Int(i64),
    Bytes(Vec<u8>),
    List(Vec<BencodeValue>),
    Dict(BTreeMap<Vec<u8>, BencodeValue>),
}

impl BencodeValue {
    pub fn from_str(s: &str) -> Self {
        Self::Bytes(s.as_bytes().to_vec())
    }

    pub fn as_int(&self) -> Option<i64> {
        match self {
            Self::Int(v) => Some(*v),
            _ => None,
        }
    }

    pub fn as_bytes(&self) -> Option<&[u8]> {
        match self {
            Self::Bytes(b) => Some(b.as_slice()),
            _ => None,
        }
    }

    pub fn as_str(&self) -> Option<&str> {
        self.as_bytes().and_then(|b| std::str::from_utf8(b).ok())
    }

    pub fn as_list(&self) -> Option<&[BencodeValue]> {
        match self {
            Self::List(l) => Some(l.as_slice()),
            _ => None,
        }
    }

    pub fn as_dict(&self) -> Option<&BTreeMap<Vec<u8>, BencodeValue>> {
        match self {
            Self::Dict(d) => Some(d),
            _ => None,
        }
    }

    pub fn get(&self, key: &[u8]) -> Option<&BencodeValue> {
        self.as_dict().and_then(|d| d.get(key))
    }
}

pub fn decode(input: &[u8]) -> Result<BencodeValue, TorrentError> {
    let (value, _) = decode_with_info_span(input)?;
    Ok(value)
}

pub fn decode_with_info_span(
    input: &[u8],
) -> Result<(BencodeValue, Option<(usize, usize)>), TorrentError> {
    if input.len() > MAX_BENCODE_BYTES {
        return Err(TorrentError::TooLarge {
            limit_bytes: MAX_BENCODE_BYTES,
        });
    }
    if input.is_empty() {
        return Err(TorrentError::InvalidBencode("empty input".into()));
    }

    let mut decoder = Decoder {
        input,
        pos: 0,
        items: 0,
        info_span: None,
    };

    let value = decoder.parse_value(0)?;
    if decoder.pos != input.len() {
        return Err(TorrentError::InvalidBencode(
            "trailing data after root bencode value".into(),
        ));
    }

    Ok((value, decoder.info_span))
}

pub fn encode(value: &BencodeValue) -> Vec<u8> {
    let mut out = Vec::new();
    encode_into(value, &mut out);
    out
}

/// The SHA-1 info hash covers the original wire bytes, including dictionary ordering.
pub(crate) fn encode_torrent_root(
    map: &BTreeMap<Vec<u8>, BencodeValue>,
    info: &[u8],
) -> Vec<u8> {
    let mut out = Vec::new();
    encode_dict(map, &mut out, Some(info));
    out
}

fn encode_into(value: &BencodeValue, out: &mut Vec<u8>) {
    match value {
        BencodeValue::Int(n) => {
            out.push(b'i');
            out.extend_from_slice(n.to_string().as_bytes());
            out.push(b'e');
        }
        BencodeValue::Bytes(bytes) => {
            out.extend_from_slice(bytes.len().to_string().as_bytes());
            out.push(b':');
            out.extend_from_slice(bytes);
        }
        BencodeValue::List(items) => {
            out.push(b'l');
            for item in items {
                encode_into(item, out);
            }
            out.push(b'e');
        }
        BencodeValue::Dict(map) => encode_dict(map, out, None),
    }
}

fn encode_dict(map: &BTreeMap<Vec<u8>, BencodeValue>, out: &mut Vec<u8>, info: Option<&[u8]>) {
    out.push(b'd');
    // BTreeMap iterates in strict lexicographical raw byte order (BEP 3).
    for (key, value) in map {
        out.extend_from_slice(key.len().to_string().as_bytes());
        out.push(b':');
        out.extend_from_slice(key);
        if let Some(info) = info.filter(|_| key == b"info") {
            out.extend_from_slice(info);
        } else {
            encode_into(value, out);
        }
    }
    out.push(b'e');
}

struct Decoder<'a> {
    input: &'a [u8],
    pos: usize,
    items: usize,
    info_span: Option<(usize, usize)>,
}

impl<'a> Decoder<'a> {
    fn parse_value(&mut self, depth: usize) -> Result<BencodeValue, TorrentError> {
        if depth > MAX_BENCODE_DEPTH {
            return Err(TorrentError::NestingTooDeep {
                max_depth: MAX_BENCODE_DEPTH,
            });
        }
        if self.pos >= self.input.len() {
            return Err(TorrentError::InvalidBencode(
                "unexpected end of bencode stream".into(),
            ));
        }

        self.items += 1;
        if self.items > MAX_BENCODE_ITEMS {
            return Err(TorrentError::InvalidBencode(
                "too many bencode items".into(),
            ));
        }

        match self.input[self.pos] {
            b'i' => self.parse_int().map(BencodeValue::Int),
            b'l' => self.parse_list(depth),
            b'd' => self.parse_dict(depth),
            b'0'..=b'9' => self.parse_bytes().map(BencodeValue::Bytes),
            other => Err(TorrentError::InvalidBencode(format!(
                "unexpected bencode token 0x{other:02x} at offset {}",
                self.pos
            ))),
        }
    }

    fn parse_int(&mut self) -> Result<i64, TorrentError> {
        // Consume 'i'
        self.pos += 1;
        let start = self.pos;

        if self.pos < self.input.len() && self.input[self.pos] == b'-' {
            self.pos += 1;
        }
        let digits_start = self.pos;
        while self.pos < self.input.len() && self.input[self.pos].is_ascii_digit() {
            self.pos += 1;
        }
        if self.pos >= self.input.len() || self.input[self.pos] != b'e' || self.pos == digits_start
        {
            return Err(TorrentError::InvalidBencode(format!(
                "malformed integer at offset {start}"
            )));
        }

        let raw = &self.input[start..self.pos];
        // Consume 'e'
        self.pos += 1;

        // BEP 3 forbids "-0" and leading zeroes like "00" or "01" or "-01".
        if raw == b"-0" {
            return Err(TorrentError::InvalidBencode(
                "negative zero integer is invalid in bencode".into(),
            ));
        }
        let digit_slice = if raw.starts_with(b"-") { &raw[1..] } else { raw };
        if digit_slice.len() > 1 && digit_slice[0] == b'0' {
            return Err(TorrentError::InvalidBencode(
                "leading zeros are invalid in bencode integers".into(),
            ));
        }

        let text = std::str::from_utf8(raw)
            .map_err(|_| TorrentError::InvalidBencode("non-utf8 integer".into()))?;
        text.parse::<i64>()
            .map_err(|_| TorrentError::InvalidBencode(format!("integer overflow: {text}")))
    }

    fn parse_bytes(&mut self) -> Result<Vec<u8>, TorrentError> {
        let len_start = self.pos;
        while self.pos < self.input.len() && self.input[self.pos].is_ascii_digit() {
            self.pos += 1;
        }
        if self.pos >= self.input.len() || self.input[self.pos] != b':' || self.pos == len_start {
            return Err(TorrentError::InvalidBencode(format!(
                "malformed byte string length at offset {len_start}"
            )));
        }

        let len_raw = &self.input[len_start..self.pos];
        if len_raw.len() > 1 && len_raw[0] == b'0' {
            return Err(TorrentError::InvalidBencode(
                "leading zeros in byte string length".into(),
            ));
        }

        let len_str = std::str::from_utf8(len_raw)
            .map_err(|_| TorrentError::InvalidBencode("invalid length encoding".into()))?;
        let length = len_str
            .parse::<usize>()
            .map_err(|_| TorrentError::InvalidBencode("byte string length overflow".into()))?;

        // Consume ':'
        self.pos += 1;
        let remaining = self.input.len() - self.pos;
        if length > remaining {
            return Err(TorrentError::InvalidBencode(
                "byte string extends past end of input".into(),
            ));
        }

        let end = self.pos + length;
        let data = self.input[self.pos..end].to_vec();
        self.pos = end;
        Ok(data)
    }

    fn parse_list(&mut self, depth: usize) -> Result<BencodeValue, TorrentError> {
        // Consume 'l'
        self.pos += 1;
        let mut items = Vec::new();
        loop {
            if self.pos >= self.input.len() {
                return Err(TorrentError::InvalidBencode("unterminated list".into()));
            }
            if self.input[self.pos] == b'e' {
                self.pos += 1;
                return Ok(BencodeValue::List(items));
            }
            items.push(self.parse_value(depth + 1)?);
        }
    }

    fn parse_dict(&mut self, depth: usize) -> Result<BencodeValue, TorrentError> {
        // Consume 'd'
        self.pos += 1;
        let mut map = BTreeMap::new();
        loop {
            if self.pos >= self.input.len() {
                return Err(TorrentError::InvalidBencode(
                    "unterminated dictionary".into(),
                ));
            }
            if self.input[self.pos] == b'e' {
                self.pos += 1;
                return Ok(BencodeValue::Dict(map));
            }
            if !self.input[self.pos].is_ascii_digit() {
                return Err(TorrentError::InvalidBencode(
                    "dictionary key must be a byte string".into(),
                ));
            }
            let key = self.parse_bytes()?;
            let value_start = self.pos;
            let value = self.parse_value(depth + 1)?;
            let value_end = self.pos;

            if depth == 0 && key.as_slice() == b"info" && self.info_span.is_none() {
                self.info_span = Some((value_start, value_end));
            }
            if map.insert(key, value).is_some() {
                return Err(TorrentError::InvalidBencode("duplicate dictionary key".into()));
            }
        }
    }
}
