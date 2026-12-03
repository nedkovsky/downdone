use base64::{engine::general_purpose::STANDARD, Engine as _};
use ring::signature;

pub const ASSET_NAME: &str = "yt-dlp.exe";
pub const CHECKSUM_LIMIT: u64 = 65_536;
pub const SIGNATURE_LIMIT: u64 = 8_192;

// https://github.com/yt-dlp/yt-dlp/blob/master/public.key
// Fingerprint AC0CBBE6848D6A873464AF4E57CF65933B5A7581, also pinned by macOS.
const PUBLISHER_RSA_KEY: &str = concat!(
    "MIICCgKCAgEA9Kxfc4xjwLdLYZbeQtXm83HAFV+zW9b/nqkI5PlhGXUxE1QoN1gDOZ4AK5R3Zv32",
    "as1IDvqQGKwetBinoO331A3/ktFxShGXXkS2HgGqqioUom1WpQ47zgTs7bt1utOxyxE0AKgO8Ez7",
    "iLdlqpqS+tDSHMq9uy8apoHTd5jb2doizvmz9Jykfwvj4BPR+MrcsA2tdszMej5mQp1Tjjrul2RB",
    "ZnVMcXUPXxQ6nfS3ASmNiwznEmKNbGmNGFomVh7c1aGbtZDs450uRY6v8gRySyJgx+6TcR5u7Pz5",
    "2rq6ZkBbQxa7pLftpYQ56SlJhq/yP9yB6h/1/vZz6EuLoqkOR6W5QfASvuFn6WohIO+S577jj32S",
    "DymMl2v9AO0KIzMIDqw/PKM0/lQpCpJCfoo12e4BzY5nAWlHSiu3wyBDmCOty8nOkFpBkE4oBX30",
    "lF1hwwjvWlzYT93o6hVoBjLQlLK25HCZFrlmO6uQEcv9OR20jNyuA1PXqrZ8ZoldVkPJ17iPSYCU",
    "Eb4eT05J8uS7cas3Jqr1jvU4xwW67NeATxDvX3F8Si/whQW81w0r7wIAK3aqpTKJ3EP8onE5Xy+q",
    "syfBChYqlteEDE3QJ+krrmU6HVwk4iJ8KE+1o47hTyinb3x9Rj+G56nc058y8QkgyBLX8nz7CF/v",
    "RiOyZJP82Y0CAwEAAQ==",
);

pub fn verified_digest(checksums: &[u8], packet: &[u8]) -> Option<String> {
    if checksums.len() as u64 > CHECKSUM_LIMIT || !verify(checksums, packet) {
        return None;
    }
    let mut matches = std::str::from_utf8(checksums)
        .ok()?
        .lines()
        .filter_map(|line| {
            let mut fields = line.split_ascii_whitespace();
            let sha256 = fields.next()?;
            let name = fields.next()?.trim_start_matches('*');
            (name == ASSET_NAME
                && fields.next().is_none()
                && sha256.len() == 64
                && sha256
                    .bytes()
                    .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()))
            .then_some(sha256)
        });
    let digest = matches.next()?;
    matches.next().is_none().then(|| digest.to_owned())
}

fn number(bytes: &[u8], offset: usize) -> Option<usize> {
    Some(u16::from_be_bytes(bytes.get(offset..offset + 2)?.try_into().ok()?) as usize)
}

fn verify(document: &[u8], packet: &[u8]) -> bool {
    // The publisher emits a single old-format tag 2 packet with a two-octet
    // length. Accept only v4 RSA signatures over the binary checksum document.
    if !(12..=SIGNATURE_LIMIT as usize).contains(&packet.len()) {
        return false;
    }
    let [0x89, _, _, 4, 0, 1, hash_algorithm, ..] = packet else {
        return false;
    };
    if number(packet, 1) != Some(packet.len() - 3) {
        return false;
    }
    let algorithm = match hash_algorithm {
        8 => &signature::RSA_PKCS1_2048_8192_SHA256,
        10 => &signature::RSA_PKCS1_2048_8192_SHA512,
        _ => return false,
    };
    let Some(hashed_end) = number(packet, 7).map(|length| 9 + length) else {
        return false;
    };
    let Some(mpi_offset) = number(packet, hashed_end).map(|length| hashed_end + 4 + length) else {
        return false;
    };
    let Some(bits @ 1..=4096) = number(packet, mpi_offset) else {
        return false;
    };
    let byte_count = bits.div_ceil(8);
    let Some(rsa_value) = packet
        .get(mpi_offset + 2..)
        .filter(|part| part.len() == byte_count)
    else {
        return false;
    };
    let Ok(key) = STANDARD.decode(PUBLISHER_RSA_KEY) else {
        return false;
    };

    // OpenPGP v4 signs the document followed by the hashed packet fields
    // and a six-byte trailer containing the field length.
    let mut message = document.to_vec();
    message.extend_from_slice(&packet[3..hashed_end]);
    message.extend_from_slice(&[4, 0xff]);
    message.extend_from_slice(&((hashed_end - 3) as u32).to_be_bytes());
    let mut rsa_signature = [0; 512];
    rsa_signature[512 - byte_count..].copy_from_slice(rsa_value);
    signature::UnparsedPublicKey::new(algorithm, key)
        .verify(&message, &rsa_signature)
        .is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    const CHECKSUMS: &[u8] = include_bytes!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../../../Tools/Fixtures/yt-dlp-2026.11.23/SHA2-256SUMS"
    ));
    const SIGNATURE: &[u8] = include_bytes!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../../../Tools/Fixtures/yt-dlp-2026.11.23/SHA2-256SUMS.sig"
    ));

    #[test]
    fn verifies_official_windows_asset_and_rejects_modified_inputs() {
        assert_eq!(
            verified_digest(CHECKSUMS, SIGNATURE).as_deref(),
            Some("622ed48023cac1daa52a3bf3a6ac38f03514de214b5f0fa069389fd0f6d17e5c")
        );

        let mut changed_document = CHECKSUMS.to_vec();
        changed_document[0] ^= 1;
        assert!(verified_digest(&changed_document, SIGNATURE).is_none());

        let mut changed_signature = SIGNATURE.to_vec();
        *changed_signature.last_mut().unwrap() ^= 1;
        assert!(verified_digest(CHECKSUMS, &changed_signature).is_none());
        for end in 0..SIGNATURE.len() {
            assert!(verified_digest(CHECKSUMS, &SIGNATURE[..end]).is_none());
        }
    }
}
