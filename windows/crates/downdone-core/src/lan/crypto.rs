use super::wire::{read_frame, write_frame};
use aes_gcm::{
    aead::{Aead, Payload},
    Aes256Gcm, KeyInit, Nonce,
};
use hkdf::Hkdf;
use p256::{
    elliptic_curve::{sec1::ToSec1Point, Generate},
    PublicKey, SecretKey,
};
use rand_core::{OsRng, RngCore};
use sha2::{Digest, Sha256};
use std::io::{self, ErrorKind};
use tokio::io::{AsyncRead, AsyncWrite};
use tokio::time::{timeout, Duration};

fn invalid() -> io::Error {
    io::Error::new(ErrorKind::InvalidData, "invalid LAN cryptographic message")
}
#[derive(Clone, Copy)]
pub enum Role {
    Sender,
    Receiver,
}
pub struct Identity {
    secret: SecretKey,
    pub reveal: [u8; 97],
}
impl Identity {
    pub fn random() -> Self {
        let secret = SecretKey::generate();
        let mut nonce = [0; 32];
        OsRng.fill_bytes(&mut nonce);
        Self::new(secret, nonce)
    }
    pub fn new(secret: SecretKey, nonce: [u8; 32]) -> Self {
        let mut reveal = [0; 97];
        let public_key = secret.public_key().to_sec1_point(false);
        reveal[..65].copy_from_slice(public_key.as_bytes());
        reveal[65..].copy_from_slice(&nonce);
        Self { secret, reveal }
    }
    pub fn commit(&self, role: Role) -> [u8; 32] {
        commitment(role, &self.reveal)
    }
}
pub fn commitment(role: Role, reveal: &[u8]) -> [u8; 32] {
    let mut h = Sha256::new();
    h.update(match role {
        Role::Sender => b"DownDone-LAN-v1/commit/sender".as_slice(),
        Role::Receiver => b"DownDone-LAN-v1/commit/receiver".as_slice(),
    });
    h.update(reveal);
    h.finalize().into()
}
pub struct Channel {
    pub transcript: [u8; 32],
    pub sas: String,
    send_key: [u8; 32],
    recv_key: [u8; 32],
    send_dir: u8,
    send_seq: u64,
    recv_seq: u64,
}
impl Channel {
    pub fn derive(role: Role, identity: &Identity, peer: &[u8]) -> io::Result<Self> {
        if peer.len() != 97 || peer[0] != 4 {
            return Err(invalid());
        }
        let public = PublicKey::from_sec1_bytes(&peer[..65]).map_err(|_| invalid())?;
        let shared = identity.secret.diffie_hellman(&public);
        let (s, r) = match role {
            Role::Sender => (identity.reveal.as_slice(), peer),
            Role::Receiver => (peer, identity.reveal.as_slice()),
        };
        let mut h = Sha256::new();
        h.update(b"DownDone-LAN-v1/transcript");
        h.update(s);
        h.update(r);
        let transcript: [u8; 32] = h.finalize().into();
        let hk = Hkdf::<Sha256>::new(Some(&transcript), shared.raw_secret_bytes());
        let mut sr = [0; 32];
        let mut rs = [0; 32];
        let mut sas = [0; 32];
        hk.expand(b"DownDone-LAN-v1/sender-to-receiver", &mut sr)
            .map_err(|_| invalid())?;
        hk.expand(b"DownDone-LAN-v1/receiver-to-sender", &mut rs)
            .map_err(|_| invalid())?;
        hk.expand(b"DownDone-LAN-v1/sas", &mut sas)
            .map_err(|_| invalid())?;
        let (send_key, recv_key, send_dir) = match role {
            Role::Sender => (sr, rs, 1),
            Role::Receiver => (rs, sr, 2),
        };
        Ok(Self {
            transcript,
            sas: format!(
                "{:06}",
                u32::from_be_bytes(sas[..4].try_into().unwrap()) % 1_000_000
            ),
            send_key,
            recv_key,
            send_dir,
            send_seq: 0,
            recv_seq: 0,
        })
    }
    pub fn encrypt(&mut self, plaintext: &[u8]) -> io::Result<Vec<u8>> {
        let mut half = SendHalf {
            key: self.send_key,
            dir: self.send_dir,
            seq: self.send_seq,
            transcript: self.transcript,
        };
        let out = half.encrypt(plaintext)?;
        self.send_seq = half.seq;
        Ok(out)
    }

    pub fn decrypt(&mut self, payload: &[u8]) -> io::Result<Vec<u8>> {
        let mut half = RecvHalf {
            key: self.recv_key,
            expected_dir: 3 - self.send_dir,
            seq: self.recv_seq,
            transcript: self.transcript,
        };
        let out = half.decrypt(payload)?;
        self.recv_seq = half.seq;
        Ok(out)
    }

    /// Splits the mutable channel state so a sender can read acknowledgements on
    /// one task while it keeps writing data on another.
    pub fn split(self) -> (SendHalf, RecvHalf) {
        (
            SendHalf {
                key: self.send_key,
                dir: self.send_dir,
                seq: self.send_seq,
                transcript: self.transcript,
            },
            RecvHalf {
                key: self.recv_key,
                expected_dir: 3 - self.send_dir,
                seq: self.recv_seq,
                transcript: self.transcript,
            },
        )
    }
}
pub struct SendHalf {
    key: [u8; 32],
    dir: u8,
    seq: u64,
    transcript: [u8; 32],
}
impl SendHalf {
    pub fn encrypt(&mut self, plaintext: &[u8]) -> io::Result<Vec<u8>> {
        if plaintext.is_empty() || self.seq == u64::MAX {
            return Err(invalid());
        }
        let mut header = [0u8; 13];
        header[0] = 0x10;
        header[1] = self.dir;
        header[5..].copy_from_slice(&self.seq.to_be_bytes());
        let mut aad = [0; 29];
        aad[..13].copy_from_slice(&header);
        aad[13..].copy_from_slice(&self.transcript[..16]);
        let cipher = Aes256Gcm::new_from_slice(&self.key).map_err(|_| invalid())?;
        let encrypted = cipher
            .encrypt(
                Nonce::from_slice(&header[1..]),
                Payload {
                    msg: plaintext,
                    aad: &aad,
                },
            )
            .map_err(|_| invalid())?;
        self.seq += 1;
        let mut out = header.to_vec();
        out.extend(encrypted);
        Ok(out)
    }
}

pub struct RecvHalf {
    key: [u8; 32],
    expected_dir: u8,
    seq: u64,
    transcript: [u8; 32],
}
impl RecvHalf {
    pub fn decrypt(&mut self, payload: &[u8]) -> io::Result<Vec<u8>> {
        if payload.len() < 30
            || payload[0] != 0x10
            || payload[1] != self.expected_dir
            || payload[2..5] != [0, 0, 0]
            || u64::from_be_bytes(payload[5..13].try_into().unwrap()) != self.seq
            || self.seq == u64::MAX
        {
            return Err(invalid());
        }
        let mut aad = [0; 29];
        aad[..13].copy_from_slice(&payload[..13]);
        aad[13..].copy_from_slice(&self.transcript[..16]);
        let cipher = Aes256Gcm::new_from_slice(&self.key).map_err(|_| invalid())?;
        let plain = cipher
            .decrypt(
                Nonce::from_slice(&payload[1..13]),
                Payload {
                    msg: &payload[13..],
                    aad: &aad,
                },
            )
            .map_err(|_| invalid())?;
        self.seq += 1;
        Ok(plain)
    }
}

pub async fn handshake<S: AsyncRead + AsyncWrite + Unpin>(
    stream: &mut S,
    role: Role,
) -> io::Result<Channel> {
    timeout(Duration::from_secs(20), async {
        let own = Identity::random();
        let peer = match role {
            Role::Sender => {
                write_frame(stream, own.commit(role).to_vec()).await?;
                let commit = read_frame(stream).await?;
                if commit.len() != 32 {
                    return Err(invalid());
                }
                write_frame(stream, own.reveal.to_vec()).await?;
                let reveal = read_frame(stream).await?;
                if commitment(Role::Receiver, &reveal).as_slice() != commit {
                    return Err(invalid());
                }
                reveal
            }
            Role::Receiver => {
                let commit = read_frame(stream).await?;
                if commit.len() != 32 {
                    return Err(invalid());
                }
                write_frame(stream, own.commit(role).to_vec()).await?;
                let reveal = read_frame(stream).await?;
                if commitment(Role::Sender, &reveal).as_slice() != commit {
                    return Err(invalid());
                }
                let channel = Channel::derive(role, &own, &reveal)?;
                write_frame(stream, own.reveal.to_vec()).await?;
                return Ok(channel);
            }
        };
        Channel::derive(role, &own, &peer)
    })
    .await
    .map_err(|_| io::Error::new(ErrorKind::TimedOut, "handshake timed out"))?
}
