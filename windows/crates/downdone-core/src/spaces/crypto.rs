use super::limits::{SharedSpaceLimits, SPACE_LIMITS};
use super::models::{validate_identifier, SpaceOperation, SpaceTransferGrant};
use crate::platform::SecretStore;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine as _;
use ring::rand::SystemRandom;
use ring::signature::{
    EcdsaKeyPair, KeyPair, UnparsedPublicKey, ECDSA_P256_SHA256_FIXED,
    ECDSA_P256_SHA256_FIXED_SIGNING,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::sync::{Arc, Mutex};
use uuid::Uuid;

const GRANT_DOMAIN: &[u8] = b"DownDone-Space-Grant-v1\0";
const OPERATION_DOMAIN: &[u8] = b"DownDone-Space-Op-v1\0";

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StoredSpaceIdentityRecord {
    pub device_id: String,
    pub private_key_pkcs8_b64: String,
}

pub trait SpaceKeyStore: Send + Sync {
    fn load_identity_record(&self) -> Result<Option<StoredSpaceIdentityRecord>, SpaceCryptoError>;
    fn save_identity_record(&self, record: &StoredSpaceIdentityRecord)
        -> Result<(), SpaceCryptoError>;
    fn delete_identity_record(&self) -> Result<(), SpaceCryptoError>;
}

pub struct SecretStoreSpaceKeyStore {
    store: Arc<dyn SecretStore>,
}

impl SecretStoreSpaceKeyStore {
    const FIXED_SLOT_ID: Uuid = Uuid::from_bytes([
        0x7d, 0x8e, 0x9a, 0x10, 0x5b, 0x4c, 0x4d, 0x3e, 0x8f, 0x1a, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x01,
    ]);

    pub fn new(store: Arc<dyn SecretStore>) -> Self {
        Self { store }
    }
}

impl SpaceKeyStore for SecretStoreSpaceKeyStore {
    fn load_identity_record(&self) -> Result<Option<StoredSpaceIdentityRecord>, SpaceCryptoError> {
        let Some(raw) = self
            .store
            .read_token(Self::FIXED_SLOT_ID)
            .map_err(|e| SpaceCryptoError::KeyStoreFailed(e.to_string()))?
        else {
            return Ok(None);
        };
        let record = serde_json::from_str(&raw)
            .map_err(|e| SpaceCryptoError::KeyStoreFailed(e.to_string()))?;
        Ok(Some(record))
    }

    fn save_identity_record(
        &self,
        record: &StoredSpaceIdentityRecord,
    ) -> Result<(), SpaceCryptoError> {
        let json = serde_json::to_string(record)
            .map_err(|e| SpaceCryptoError::KeyStoreFailed(e.to_string()))?;
        self.store
            .save_token(&json, Self::FIXED_SLOT_ID)
            .map_err(|e| SpaceCryptoError::KeyStoreFailed(e.to_string()))
    }

    fn delete_identity_record(&self) -> Result<(), SpaceCryptoError> {
        self.store
            .delete_token(Self::FIXED_SLOT_ID)
            .map_err(|e| SpaceCryptoError::KeyStoreFailed(e.to_string()))
    }
}

#[derive(Default)]
pub struct InMemorySpaceKeyStore {
    inner: Mutex<Option<StoredSpaceIdentityRecord>>,
}

impl InMemorySpaceKeyStore {
    pub fn new(initial: Option<StoredSpaceIdentityRecord>) -> Self {
        Self {
            inner: Mutex::new(initial),
        }
    }
}

impl SpaceKeyStore for InMemorySpaceKeyStore {
    fn load_identity_record(&self) -> Result<Option<StoredSpaceIdentityRecord>, SpaceCryptoError> {
        let guard = self
            .inner
            .lock()
            .map_err(|_| SpaceCryptoError::KeyStoreFailed("lock poisoned".to_string()))?;
        Ok(guard.clone())
    }

    fn save_identity_record(
        &self,
        record: &StoredSpaceIdentityRecord,
    ) -> Result<(), SpaceCryptoError> {
        let mut guard = self
            .inner
            .lock()
            .map_err(|_| SpaceCryptoError::KeyStoreFailed("lock poisoned".to_string()))?;
        *guard = Some(record.clone());
        Ok(())
    }

    fn delete_identity_record(&self) -> Result<(), SpaceCryptoError> {
        let mut guard = self
            .inner
            .lock()
            .map_err(|_| SpaceCryptoError::KeyStoreFailed("lock poisoned".to_string()))?;
        *guard = None;
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum SpaceCryptoError {
    #[error("key store error: {0}")]
    KeyStoreFailed(String),
    #[error("invalid field encoding: {0}")]
    EncodingFailed(String),
    #[error("invalid public key")]
    InvalidPublicKey,
    #[error("invalid signature")]
    InvalidSignature,
    #[error("expired transfer grant")]
    ExpiredGrant,
    #[error("lease duration {actual_ms}ms exceeds limit {max_ms}ms")]
    LeaseTooLong { actual_ms: i64, max_ms: i64 },
    #[error("wrong space_id in grant")]
    WrongSpace,
    #[error("stale access generation (expected {expected}, got {actual})")]
    StaleAccessGeneration { expected: u64, actual: u64 },
    #[error("wrong owner_device_id in grant")]
    WrongOwner,
    #[error("wrong requester_device_id in grant")]
    WrongRequester,
    #[error("wrong item_id in grant")]
    WrongItem,
    #[error("wrong content_version in grant")]
    WrongContentVersion,
    #[error("grant replay detected for grant_id '{0}'")]
    GrantReplayDetected(String),
}

pub struct SpaceDeviceIdentity {
    pub device_id: String,
    keypair: EcdsaKeyPair,
    pkcs8_der: Vec<u8>,
}

impl SpaceDeviceIdentity {
    pub fn generate() -> Result<Self, SpaceCryptoError> {
        let rng = SystemRandom::new();
        let pkcs8 = EcdsaKeyPair::generate_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &rng)
            .map_err(|_| SpaceCryptoError::EncodingFailed("generate_pkcs8".to_string()))?;
        let pkcs8_der = pkcs8.as_ref().to_vec();
        let keypair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &pkcs8_der, &rng)
            .map_err(|_| SpaceCryptoError::EncodingFailed("from_pkcs8".to_string()))?;
        Ok(Self {
            device_id: Uuid::new_v4().to_string(),
            keypair,
            pkcs8_der,
        })
    }

    pub fn from_record(record: &StoredSpaceIdentityRecord) -> Result<Self, SpaceCryptoError> {
        validate_identifier(&record.device_id, "device_id", 128)
            .map_err(|e| SpaceCryptoError::EncodingFailed(e.to_string()))?;
        let pkcs8_der = URL_SAFE_NO_PAD
            .decode(&record.private_key_pkcs8_b64)
            .map_err(|e| SpaceCryptoError::EncodingFailed(e.to_string()))?;
        let rng = SystemRandom::new();
        let keypair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &pkcs8_der, &rng)
            .map_err(|_| SpaceCryptoError::EncodingFailed("invalid pkcs8 key".to_string()))?;
        Ok(Self {
            device_id: record.device_id.clone(),
            keypair,
            pkcs8_der,
        })
    }

    pub fn to_record(&self) -> StoredSpaceIdentityRecord {
        StoredSpaceIdentityRecord {
            device_id: self.device_id.clone(),
            private_key_pkcs8_b64: URL_SAFE_NO_PAD.encode(&self.pkcs8_der),
        }
    }

    pub fn load_or_create(store: &dyn SpaceKeyStore) -> Result<Self, SpaceCryptoError> {
        if let Some(existing) = store.load_identity_record()? {
            return Self::from_record(&existing);
        }
        let fresh = Self::generate()?;
        store.save_identity_record(&fresh.to_record())?;
        Ok(fresh)
    }

    pub fn public_key_bytes(&self) -> &[u8] {
        self.keypair.public_key().as_ref()
    }

    pub fn public_key_b64(&self) -> String {
        URL_SAFE_NO_PAD.encode(self.public_key_bytes())
    }

    pub fn sign(&self, message: &[u8]) -> Result<String, SpaceCryptoError> {
        let rng = SystemRandom::new();
        let sig = self
            .keypair
            .sign(&rng, message)
            .map_err(|_| SpaceCryptoError::EncodingFailed("sign failed".to_string()))?;
        Ok(URL_SAFE_NO_PAD.encode(sig.as_ref()))
    }

    pub fn sign_transfer_grant(
        &self,
        mut grant: SpaceTransferGrant,
    ) -> Result<SpaceTransferGrant, SpaceCryptoError> {
        let canonical = canonical_grant_bytes(&grant)?;
        grant.signature_b64 = self.sign(&canonical)?;
        Ok(grant)
    }

    pub fn sign_operation(&self, mut op: SpaceOperation) -> Result<SpaceOperation, SpaceCryptoError> {
        let canonical = canonical_operation_bytes(&op)?;
        op.signature_b64 = self.sign(&canonical)?;
        Ok(op)
    }
}

pub fn canonical_grant_bytes(grant: &SpaceTransferGrant) -> Result<Vec<u8>, SpaceCryptoError> {
    let checks = [
        validate_identifier(&grant.grant_id, "grant_id", 128),
        validate_identifier(&grant.space_id, "space_id", 128),
        validate_identifier(&grant.organizer_device_id, "organizer_device_id", 128),
        validate_identifier(&grant.requester_device_id, "requester_device_id", 128),
        validate_identifier(&grant.owner_device_id, "owner_device_id", 128),
        validate_identifier(&grant.item_id, "item_id", 128),
        validate_identifier(&grant.content_version, "content_version", 256),
        validate_identifier(&grant.transfer_id, "transfer_id", 128),
    ];
    for check in checks {
        check.map_err(|e| SpaceCryptoError::EncodingFailed(e.to_string()))?;
    }

    let body = format!(
        "{}|{}|{}|{}|{}|{}|{}|{}|{}|{}|{}",
        grant.grant_id,
        grant.space_id,
        grant.access_generation,
        grant.organizer_device_id,
        grant.requester_device_id,
        grant.owner_device_id,
        grant.item_id,
        grant.content_version,
        grant.transfer_id,
        grant.issued_at_ms,
        grant.expires_at_ms
    );

    let mut out = Vec::with_capacity(GRANT_DOMAIN.len() + body.len());
    out.extend_from_slice(GRANT_DOMAIN);
    out.extend_from_slice(body.as_bytes());
    Ok(out)
}

pub fn canonical_operation_bytes(op: &SpaceOperation) -> Result<Vec<u8>, SpaceCryptoError> {
    validate_identifier(&op.op_id, "op_id", 128)
        .map_err(|e| SpaceCryptoError::EncodingFailed(e.to_string()))?;
    validate_identifier(&op.space_id, "space_id", 128)
        .map_err(|e| SpaceCryptoError::EncodingFailed(e.to_string()))?;
    validate_identifier(&op.author_device_id, "author_device_id", 128)
        .map_err(|e| SpaceCryptoError::EncodingFailed(e.to_string()))?;
    if let Some(target_id) = op.target_item_id.as_deref() {
        if !target_id.is_empty() {
            validate_identifier(target_id, "target_item_id", 128)
                .map_err(|e| SpaceCryptoError::EncodingFailed(e.to_string()))?;
        }
    }

    let digest = Sha256::digest(op.payload_json.as_bytes());
    let mut payload_hash_hex = String::with_capacity(64);
    for byte in digest {
        payload_hash_hex.push_str(&format!("{byte:02x}"));
    }

    let body = format!(
        "{}|{}|{}|{}|{}|{}|{}|{}|{}",
        op.op_id,
        op.space_id,
        op.author_device_id,
        op.base_item_revision,
        op.action.as_str(),
        op.target_item_id.as_deref().unwrap_or(""),
        op.access_generation,
        op.created_at_ms,
        payload_hash_hex
    );

    let mut out = Vec::with_capacity(OPERATION_DOMAIN.len() + body.len());
    out.extend_from_slice(OPERATION_DOMAIN);
    out.extend_from_slice(body.as_bytes());
    Ok(out)
}

pub fn verify_signature(
    message: &[u8],
    signature_b64: &str,
    public_key_b64: &str,
) -> Result<(), SpaceCryptoError> {
    let key_bytes = URL_SAFE_NO_PAD
        .decode(public_key_b64)
        .map_err(|_| SpaceCryptoError::InvalidPublicKey)?;
    if key_bytes.len() != 65 || key_bytes[0] != 0x04 {
        return Err(SpaceCryptoError::InvalidPublicKey);
    }
    let sig_bytes = URL_SAFE_NO_PAD
        .decode(signature_b64)
        .map_err(|_| SpaceCryptoError::InvalidSignature)?;
    if sig_bytes.len() != 64 {
        return Err(SpaceCryptoError::InvalidSignature);
    }
    let peer = UnparsedPublicKey::new(&ECDSA_P256_SHA256_FIXED, &key_bytes);
    peer.verify(message, &sig_bytes)
        .map_err(|_| SpaceCryptoError::InvalidSignature)
}

#[allow(clippy::too_many_arguments)]
pub fn verify_transfer_grant(
    grant: &SpaceTransferGrant,
    organizer_public_key_b64: &str,
    expected_space_id: &str,
    expected_access_generation: u64,
    expected_owner_device_id: &str,
    expected_requester_device_id: &str,
    expected_item_id: &str,
    expected_content_version: &str,
    now_ms: i64,
    limits: &SharedSpaceLimits,
) -> Result<(), SpaceCryptoError> {
    let canonical = canonical_grant_bytes(grant)?;
    verify_signature(&canonical, &grant.signature_b64, organizer_public_key_b64)?;

    if grant.space_id != expected_space_id {
        return Err(SpaceCryptoError::WrongSpace);
    }
    if grant.access_generation != expected_access_generation {
        return Err(SpaceCryptoError::StaleAccessGeneration {
            expected: expected_access_generation,
            actual: grant.access_generation,
        });
    }
    if grant.owner_device_id != expected_owner_device_id {
        return Err(SpaceCryptoError::WrongOwner);
    }
    if grant.requester_device_id != expected_requester_device_id {
        return Err(SpaceCryptoError::WrongRequester);
    }
    if grant.item_id != expected_item_id {
        return Err(SpaceCryptoError::WrongItem);
    }
    if grant.content_version != expected_content_version {
        return Err(SpaceCryptoError::WrongContentVersion);
    }

    let max_lease_ms = limits.transfer_lease_ttl_seconds * 1000;
    let actual_lease_ms = grant.expires_at_ms - grant.issued_at_ms;
    if actual_lease_ms < 0 || actual_lease_ms > max_lease_ms {
        return Err(SpaceCryptoError::LeaseTooLong {
            actual_ms: actual_lease_ms,
            max_ms: max_lease_ms,
        });
    }
    if now_ms > grant.expires_at_ms {
        return Err(SpaceCryptoError::ExpiredGrant);
    }
    Ok(())
}

pub fn verify_transfer_grant_default(
    grant: &SpaceTransferGrant,
    organizer_public_key_b64: &str,
    expected_space_id: &str,
    expected_access_generation: u64,
    expected_owner_device_id: &str,
    expected_requester_device_id: &str,
    expected_item_id: &str,
    expected_content_version: &str,
    now_ms: i64,
) -> Result<(), SpaceCryptoError> {
    verify_transfer_grant(
        grant,
        organizer_public_key_b64,
        expected_space_id,
        expected_access_generation,
        expected_owner_device_id,
        expected_requester_device_id,
        expected_item_id,
        expected_content_version,
        now_ms,
        &SPACE_LIMITS,
    )
}

pub fn verify_operation(
    op: &SpaceOperation,
    author_public_key_b64: &str,
) -> Result<(), SpaceCryptoError> {
    let canonical = canonical_operation_bytes(op)?;
    verify_signature(&canonical, &op.signature_b64, author_public_key_b64)
}

#[derive(Default)]
pub struct SpaceGrantReplayGuard {
    seen: Mutex<HashMap<String, i64>>,
}

impl SpaceGrantReplayGuard {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn redeem(&self, grant: &SpaceTransferGrant, now_ms: i64) -> Result<(), SpaceCryptoError> {
        let mut seen = self
            .seen
            .lock()
            .map_err(|_| SpaceCryptoError::KeyStoreFailed("lock poisoned".to_string()))?;
        seen.retain(|_, exp| *exp >= now_ms);
        let key = format!(
            "{}:{}:{}:{}",
            grant.space_id, grant.access_generation, grant.grant_id, grant.transfer_id
        );
        if seen.contains_key(&key) {
            return Err(SpaceCryptoError::GrantReplayDetected(
                grant.grant_id.clone(),
            ));
        }
        seen.insert(key, grant.expires_at_ms);
        Ok(())
    }
}
