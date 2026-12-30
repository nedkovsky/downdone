use super::limits::{SharedSpaceLimits, SPACE_LIMITS};
use super::models::{validate_identifier, SpaceOperation, SpaceTransferGrant};
use crate::platform::SecretStore;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use base64::Engine as _;
use ring::hmac;
use ring::rand::SystemRandom;
use ring::signature::{
    EcdsaKeyPair, KeyPair, UnparsedPublicKey, ECDSA_P256_SHA256_FIXED,
    ECDSA_P256_SHA256_FIXED_SIGNING,
};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fmt;
use std::sync::atomic::{compiler_fence, Ordering};
use std::sync::{Arc, Mutex};
use url::Url;
use uuid::Uuid;

const GRANT_DOMAIN: &[u8] = b"DownDone-Space-Grant-v1\0";
const OPERATION_DOMAIN: &[u8] = b"DownDone-Space-Op-v1\0";
const HOST_TOKEN_SLOT_DOMAIN: &str = "dd-space-host-v1:";
const HOST_AUTH_DOMAIN: &str = "dd-space-host-v1:";

fn zeroize_str(value: &mut String) {
    // SAFETY: `value` is exclusively owned; overwriting with zero bytes keeps valid UTF-8.
    unsafe {
        for byte in value.as_bytes_mut() {
            std::ptr::write_volatile(byte, 0);
        }
    }
    compiler_fence(Ordering::SeqCst);
    value.clear();
}

fn zeroize_bytes(bytes: &mut [u8]) {
    for byte in bytes {
        // SAFETY: `byte` is a valid mutable reference to initialized memory.
        unsafe { std::ptr::write_volatile(byte, 0) };
    }
    compiler_fence(Ordering::SeqCst);
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SpaceHostCredential {
    pub origin: String,
    pub space_id: String,
    pub organizer_device_id: String,
    pub token: String,
}

impl fmt::Debug for SpaceHostCredential {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("SpaceHostCredential")
            .field("origin", &self.origin)
            .field("space_id", &self.space_id)
            .field("organizer_device_id", &self.organizer_device_id)
            .field("token", &"[REDACTED]")
            .finish()
    }
}

impl Drop for SpaceHostCredential {
    fn drop(&mut self) {
        zeroize_str(&mut self.token);
    }
}

impl SpaceHostCredential {
    pub fn slot(space_id: &str) -> Uuid {
        let mut hasher = Sha256::new();
        hasher.update(HOST_TOKEN_SLOT_DOMAIN.as_bytes());
        hasher.update(space_id.as_bytes());
        let digest = hasher.finalize();
        let mut bytes = [0u8; 16];
        bytes.copy_from_slice(&digest[..16]);
        Uuid::from_bytes(bytes)
    }

    pub fn validate(
        &self,
        expected_origin: &str,
        expected_space_id: &str,
        expected_organizer_device_id: &str,
    ) -> Result<(), SpaceCryptoError> {
        if self.space_id != expected_space_id {
            return Err(SpaceCryptoError::WrongSpace);
        }
        if self.organizer_device_id != expected_organizer_device_id {
            return Err(SpaceCryptoError::WrongOwner);
        }
        let normalized_expected = normalize_verified_origin(expected_origin, expected_origin)?;
        let normalized_actual = normalize_verified_origin(&self.origin, &normalized_expected)?;
        if normalized_actual != normalized_expected {
            return Err(SpaceCryptoError::WrongOrigin);
        }
        validate_host_token(&self.token)?;
        Ok(())
    }

    pub fn host_auth_proof(&self, nonce: &str) -> Result<String, SpaceCryptoError> {
        if nonce.len() != 64 || !nonce.bytes().all(|b| b.is_ascii_hexdigit()) {
            return Err(SpaceCryptoError::InvalidChallenge);
        }
        validate_host_token(&self.token)?;
        let mut token_hash = Sha256::digest(self.token.as_bytes()).to_vec();
        let key = hmac::Key::new(hmac::HMAC_SHA256, &token_hash);
        zeroize_bytes(&mut token_hash);
        let challenge = format!("{HOST_AUTH_DOMAIN}{}:{nonce}", self.space_id);
        let tag = hmac::sign(&key, challenge.as_bytes());
        Ok(tag
            .as_ref()
            .iter()
            .map(|b| format!("{b:02x}"))
            .collect())
    }
}

pub fn validate_host_token(token: &str) -> Result<(), SpaceCryptoError> {
    if token.len() != 43 {
        return Err(SpaceCryptoError::InvalidHostToken);
    }
    let mut decoded = URL_SAFE_NO_PAD
        .decode(token)
        .map_err(|_| SpaceCryptoError::InvalidHostToken)?;
    let valid = decoded.len() == 32 && URL_SAFE_NO_PAD.encode(&decoded) == token;
    zeroize_bytes(&mut decoded);
    if !valid {
        return Err(SpaceCryptoError::InvalidHostToken);
    }
    Ok(())
}

fn canonical_origin(raw: &str) -> Result<(String, String, Option<u16>), SpaceCryptoError> {
    let url = Url::parse(raw.trim()).map_err(|_| SpaceCryptoError::WrongOrigin)?;
    if !url.username().is_empty()
        || url.password().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
        || (url.path() != "" && url.path() != "/")
    {
        return Err(SpaceCryptoError::WrongOrigin);
    }
    let scheme = url.scheme().to_ascii_lowercase();
    let host = url
        .host_str()
        .map(|h| h.to_ascii_lowercase())
        .filter(|h| !h.is_empty())
        .ok_or(SpaceCryptoError::WrongOrigin)?;
    let port = url.port();
    let origin = match port {
        Some(p) => format!("{scheme}://{host}:{p}"),
        None => format!("{scheme}://{host}"),
    };
    Ok((origin, scheme, port.or_else(|| url.port_or_known_default())))
}

pub fn normalize_verified_origin(raw: &str, allowed_origin: &str) -> Result<String, SpaceCryptoError> {
    let (allowed, allowed_scheme, allowed_port) = canonical_origin(allowed_origin)?;
    let allowed_url = Url::parse(&allowed).map_err(|_| SpaceCryptoError::WrongOrigin)?;
    let allowed_host = allowed_url
        .host_str()
        .map(|h| h.to_ascii_lowercase())
        .unwrap_or_default();
    let allowed_is_loopback_http = allowed_scheme == "http"
        && matches!(allowed_host.as_str(), "127.0.0.1" | "localhost")
        && allowed_port.is_some();
    if allowed_scheme != "https" && !allowed_is_loopback_http {
        return Err(SpaceCryptoError::WrongOrigin);
    }
    let (actual, actual_scheme, _) = canonical_origin(raw)?;
    if actual_scheme != allowed_scheme || actual != allowed {
        return Err(SpaceCryptoError::WrongOrigin);
    }
    Ok(actual)
}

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
    fn load_host_credential(
        &self,
        space_id: &str,
    ) -> Result<Option<SpaceHostCredential>, SpaceCryptoError>;
    fn save_host_credential(&self, credential: &SpaceHostCredential) -> Result<(), SpaceCryptoError>;
    fn delete_host_credential(&self, space_id: &str) -> Result<(), SpaceCryptoError>;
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

    fn load_host_credential(
        &self,
        space_id: &str,
    ) -> Result<Option<SpaceHostCredential>, SpaceCryptoError> {
        let Some(mut raw) = self
            .store
            .read_token(SpaceHostCredential::slot(space_id))
            .map_err(|_| SpaceCryptoError::KeyStoreUnavailable("secret store unavailable".into()))?
        else {
            return Ok(None);
        };
        let parsed = serde_json::from_str::<SpaceHostCredential>(&raw);
        zeroize_str(&mut raw);
        let credential = parsed.map_err(|_| SpaceCryptoError::InvalidHostCredential)?;
        Ok(Some(credential))
    }

    fn save_host_credential(&self, credential: &SpaceHostCredential) -> Result<(), SpaceCryptoError> {
        validate_host_token(&credential.token)?;
        let mut json = serde_json::to_string(credential)
            .map_err(|_| SpaceCryptoError::InvalidHostCredential)?;
        let res = self
            .store
            .save_token(&json, SpaceHostCredential::slot(&credential.space_id))
            .map_err(|_| SpaceCryptoError::KeyStoreUnavailable("secret store unavailable".into()));
        zeroize_str(&mut json);
        res
    }

    fn delete_host_credential(&self, space_id: &str) -> Result<(), SpaceCryptoError> {
        self.store
            .delete_token(SpaceHostCredential::slot(space_id))
            .map_err(|_| SpaceCryptoError::KeyStoreUnavailable("secret store unavailable".into()))
    }
}

#[derive(Default)]
pub struct InMemorySpaceKeyStore {
    inner: Mutex<Option<StoredSpaceIdentityRecord>>,
    hosts: Mutex<HashMap<String, SpaceHostCredential>>,
}

impl InMemorySpaceKeyStore {
    pub fn new(initial: Option<StoredSpaceIdentityRecord>) -> Self {
        Self {
            inner: Mutex::new(initial),
            hosts: Mutex::new(HashMap::new()),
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

    fn load_host_credential(
        &self,
        space_id: &str,
    ) -> Result<Option<SpaceHostCredential>, SpaceCryptoError> {
        let guard = self
            .hosts
            .lock()
            .map_err(|_| SpaceCryptoError::KeyStoreUnavailable("lock poisoned".to_string()))?;
        Ok(guard.get(space_id).cloned())
    }

    fn save_host_credential(&self, credential: &SpaceHostCredential) -> Result<(), SpaceCryptoError> {
        validate_host_token(&credential.token)?;
        let mut guard = self
            .hosts
            .lock()
            .map_err(|_| SpaceCryptoError::KeyStoreUnavailable("lock poisoned".to_string()))?;
        guard.insert(credential.space_id.clone(), credential.clone());
        Ok(())
    }

    fn delete_host_credential(&self, space_id: &str) -> Result<(), SpaceCryptoError> {
        let mut guard = self
            .hosts
            .lock()
            .map_err(|_| SpaceCryptoError::KeyStoreUnavailable("lock poisoned".to_string()))?;
        guard.remove(space_id);
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)]
pub enum SpaceCryptoError {
    #[error("key store error: {0}")]
    KeyStoreFailed(String),
    #[error("secret store unavailable: {0}")]
    KeyStoreUnavailable(String),
    #[error("invalid field encoding: {0}")]
    EncodingFailed(String),
    #[error("invalid public key")]
    InvalidPublicKey,
    #[error("invalid signature")]
    InvalidSignature,
    #[error("invalid host token")]
    InvalidHostToken,
    #[error("invalid host credential")]
    InvalidHostCredential,
    #[error("wrong origin")]
    WrongOrigin,
    #[error("invalid host challenge")]
    InvalidChallenge,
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
    #[error("wrong transfer context")]
    WrongTransferContext,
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

    let seconds = limits.transfer_lease_ttl_seconds.min(super::limits::SPACE_LIMITS.transfer_lease_ttl_seconds);
    if seconds <= 0 || grant.issued_at_ms < 0 || grant.expires_at_ms <= grant.issued_at_ms {
        return Err(SpaceCryptoError::ExpiredGrant);
    }
    let max_lease_ms = seconds * 1000;
    let actual_lease_ms = grant.expires_at_ms - grant.issued_at_ms;
    if actual_lease_ms > max_lease_ms {
        return Err(SpaceCryptoError::LeaseTooLong {
            actual_ms: actual_lease_ms,
            max_ms: max_lease_ms,
        });
    }
    if now_ms < grant.issued_at_ms || now_ms >= grant.expires_at_ms {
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
    pub fn is_redeemed(&self, grant: &SpaceTransferGrant, now: i64) -> bool {
        let key = format!(
            "{}:{}:{}:{}",
            grant.space_id, grant.access_generation, grant.grant_id, grant.transfer_id
        );
        now < grant.expires_at_ms
            && self
                .seen
                .lock()
                .is_ok_and(|seen| seen.get(&key) == Some(&grant.expires_at_ms))
    }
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

/// Built from the authenticated peer and the current publication, never from the grant.
pub struct SpaceTransferContext<'a> {
    pub organizer_device_id: &'a str,
    pub organizer_public_key_b64: &'a str,
    pub space_id: &'a str,
    pub access_generation: u64,
    pub space_expiry: Option<i64>,
    pub owner_device_id: &'a str,
    pub requester_device_id: &'a str,
    pub item_id: &'a str,
    pub content_version: &'a str,
    pub transfer_id: &'a str,
}

impl SpaceTransferContext<'_> {
    pub fn accept(
        &self,
        grant: &SpaceTransferGrant,
        now_ms: i64,
        replay: &SpaceGrantReplayGuard,
    ) -> Result<(), SpaceCryptoError> {
        if self.transfer_id.is_empty()
            || grant.grant_id.is_empty()
            || grant.transfer_id != self.transfer_id
            || grant.organizer_device_id != self.organizer_device_id
            || grant.expires_at_ms > self.space_expiry.unwrap_or(i64::MAX)
        {
            return Err(SpaceCryptoError::WrongTransferContext);
        }
        verify_transfer_grant_default(
            grant, self.organizer_public_key_b64, self.space_id, self.access_generation,
            self.owner_device_id, self.requester_device_id, self.item_id, self.content_version, now_ms,
        )?;
        replay.redeem(grant, now_ms)
    }
}
