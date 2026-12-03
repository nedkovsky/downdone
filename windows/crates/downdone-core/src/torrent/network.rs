use super::{
    bencode::{encode_torrent_root, BencodeValue},
    parser::{parse_torrent_document, ParsedMagnet, TorrentDocument},
    TorrentError,
};
use crate::http::{resolve_and_validate_host, validate_public_url};
use std::{collections::HashMap, time::Duration};
use tokio::task::JoinSet;
use url::Url;

const TRACKER_DNS_TIMEOUT: Duration = Duration::from_secs(8);

pub(super) async fn prepare_magnet_for_aria2(mut magnet: ParsedMagnet) -> String {
    let verified = verify_trackers(&magnet.trackers).await;
    magnet.trackers = magnet
        .trackers
        .iter()
        .filter_map(|tracker| verified.get(tracker).cloned())
        .collect();
    magnet.sanitized_uri()
}

pub(super) async fn prepare_torrent_for_aria2(
    bytes: &[u8],
    expected_info_hash: Option<&str>,
) -> Result<(Vec<u8>, bool), TorrentError> {
    let TorrentDocument {
        mut root,
        info,
        metadata,
    } = parse_torrent_document(bytes)?;
    if expected_info_hash.is_some_and(|expected| metadata.info_hash != expected) {
        return Err(TorrentError::InvalidMetadata(
            "saved torrent info hash changed".into(),
        ));
    }

    let verified_trackers = verify_trackers(&metadata.trackers).await;
    let tracker = |value: &BencodeValue| {
        verified_trackers
            .get(value.as_str()?.trim())
            .map(|url| BencodeValue::from_str(url))
    };

    // The runtime file only needs the v1 info dictionary, trackers and HTTP(S) web seeds.
    // Remove supplied DHT bootstrap nodes and preserve the original tracker tier ordering.
    root.retain(|key, value| {
        let verified = match key.as_slice() {
            b"info" => return true,
            b"announce" => tracker(value),
            b"announce-list" => {
                let tiers = value
                    .as_list()
                    .unwrap_or_default()
                    .iter()
                    .filter_map(BencodeValue::as_list)
                    .filter_map(|tier| nonempty_list(tier.iter().filter_map(tracker).collect()))
                    .collect();
                nonempty_list(tiers)
            }
            b"url-list" | b"httpseeds" => match value {
                BencodeValue::List(seeds) => {
                    nonempty_list(seeds.iter().filter_map(verify_web_seed).collect())
                }
                _ => verify_web_seed(value),
            },
            _ => None,
        };
        if let Some(verified) = verified {
            *value = verified;
            true
        } else {
            false
        }
    });

    Ok((encode_torrent_root(&root, info), metadata.is_private))
}

fn nonempty_list(values: Vec<BencodeValue>) -> Option<BencodeValue> {
    (!values.is_empty()).then_some(BencodeValue::List(values))
}

fn verify_web_seed(value: &BencodeValue) -> Option<BencodeValue> {
    let url = validate_public_url(value.as_str()?).ok()?;
    Some(BencodeValue::from_str(url.as_str()))
}

async fn verify_trackers(trackers: &[String]) -> HashMap<String, String> {
    let mut checks = JoinSet::new();
    for tracker in trackers {
        let original = tracker.clone();
        checks.spawn(async move {
            let verified = verify_tracker(&original).await;
            (original, verified)
        });
    }

    let mut verified = HashMap::with_capacity(trackers.len());
    while let Some(result) = checks.join_next().await {
        if let Ok((original, Some(url))) = result {
            verified.insert(original, url);
        }
    }
    verified
}

async fn verify_tracker(raw: &str) -> Option<String> {
    let mut url = Url::parse(raw).ok()?;
    if url.scheme() != "udp" {
        // The HTTP proxy checks and pins the destination on each connection.
        return validate_public_url(raw).ok().map(Into::into);
    }

    // aria2 sends UDP without a proxy. Give it a verified literal so DNS cannot change later.
    let addresses = tokio::time::timeout(
        TRACKER_DNS_TIMEOUT,
        resolve_and_validate_host(url.host_str()?, url.port()?),
    )
    .await
    .ok()?
    .ok()?;
    let address = addresses
        .iter()
        .find(|address| address.is_ipv4())
        .or_else(|| addresses.first())?;
    url.set_ip_host(address.ip()).ok()?;
    url.set_fragment(None);
    Some(url.into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::torrent::bencode::decode_with_info_span;
    use std::collections::BTreeMap;

    #[tokio::test]
    async fn preserves_info_and_tracker_tiers_while_filtering_runtime_metadata() {
        // The info dictionary deliberately retains its original key order.
        let info =
            b"d4:name8:file.bin6:lengthi1e12:piece lengthi16384e6:pieces20:00000000000000000000e";
        let value = BencodeValue::from_str;
        let root = BTreeMap::from([
            (b"info".to_vec(), BencodeValue::Int(0)),
            (b"announce".to_vec(), value("udp://127.0.0.1:6969/announce")),
            (
                b"announce-list".to_vec(),
                BencodeValue::List(vec![
                    BencodeValue::List(vec![
                        value("udp://9.9.9.9:6969/announce"),
                        value("udp://localhost:6969/announce"),
                    ]),
                    BencodeValue::List(vec![value("https://tracker.example.org/announce")]),
                ]),
            ),
            (b"nodes".to_vec(), BencodeValue::List(vec![])),
            (
                b"url-list".to_vec(),
                BencodeValue::List(vec![
                    value("ftp://example.org/file.bin"),
                    value("https://example.org/file.bin"),
                ]),
            ),
        ]);
        let source = encode_torrent_root(&root, info);
        let original = parse_torrent_document(&source).unwrap();
        let (runtime, is_private) =
            prepare_torrent_for_aria2(&source, Some(&original.metadata.info_hash))
                .await
                .unwrap();
        let (runtime_root, span) = decode_with_info_span(&runtime).unwrap();
        let (start, end) = span.unwrap();
        assert_eq!(&runtime[start..end], info);
        assert!(!is_private);
        assert!(runtime_root.get(b"announce").is_none());
        assert!(runtime_root.get(b"nodes").is_none());
        assert_eq!(
            runtime_root.get(b"announce-list").unwrap(),
            &BencodeValue::List(vec![
                BencodeValue::List(vec![value("udp://9.9.9.9:6969/announce")]),
                BencodeValue::List(vec![value("https://tracker.example.org/announce")]),
            ]),
        );
        assert_eq!(
            runtime_root.get(b"url-list").unwrap(),
            &BencodeValue::List(vec![value("https://example.org/file.bin")]),
        );
    }
}
