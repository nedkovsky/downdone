use crate::util::{credential_target_name, to_wide_null, zeroize_bytes};
use downdone_core::platform::{PlatformError, SecretStore};
use uuid::Uuid;
use windows_sys::Win32::Foundation::{GetLastError, ERROR_NOT_FOUND};
use windows_sys::Win32::Security::Credentials::{
    CredDeleteW, CredFree, CredReadW, CredWriteW, CREDENTIALW, CRED_PERSIST_LOCAL_MACHINE,
    CRED_TYPE_GENERIC,
};

#[derive(Debug, Default, Clone, Copy)]
pub struct WindowsSecretStore;

struct SecretBytes(Vec<u8>);
impl Drop for SecretBytes {
    fn drop(&mut self) {
        zeroize_bytes(&mut self.0);
    }
}
struct Credential(*mut CREDENTIALW);
impl Drop for Credential {
    fn drop(&mut self) {
        // SAFETY: CredReadW returned this allocation, including the blob, and it
        // remains exclusively owned by this guard until CredFree is called.
        unsafe {
            let credential = &mut *self.0;
            if !credential.CredentialBlob.is_null() && credential.CredentialBlobSize != 0 {
                zeroize_bytes(std::slice::from_raw_parts_mut(
                    credential.CredentialBlob,
                    credential.CredentialBlobSize as usize,
                ));
            }
            CredFree(self.0.cast());
        }
    }
}
impl SecretStore for WindowsSecretStore {
    fn save_token(&self, token: &str, account_id: Uuid) -> Result<(), PlatformError> {
        let mut target = to_wide_null(&credential_target_name(account_id));
        let mut user = to_wide_null("DownDone");
        let mut bytes = SecretBytes(token.as_bytes().to_vec());
        let len = u32::try_from(bytes.0.len())
            .map_err(|_| PlatformError::Other("Credential is too large".into()))?;
        // SAFETY: CREDENTIALW is a plain C struct; zero is valid for unused fields.
        let mut credential: CREDENTIALW = unsafe { std::mem::zeroed() };
        credential.Type = CRED_TYPE_GENERIC;
        credential.TargetName = target.as_mut_ptr();
        credential.UserName = user.as_mut_ptr();
        credential.CredentialBlobSize = len;
        credential.CredentialBlob = bytes.0.as_mut_ptr();
        credential.Persist = CRED_PERSIST_LOCAL_MACHINE;
        // SAFETY: all pointers reference live buffers for the duration of the call.
        if unsafe { CredWriteW(&credential, 0) } == 0 {
            return Err(std::io::Error::last_os_error().into());
        }
        Ok(())
    }
    fn read_token(&self, account_id: Uuid) -> Result<Option<String>, PlatformError> {
        let target = to_wide_null(&credential_target_name(account_id));
        let mut raw = std::ptr::null_mut();
        // SAFETY: target is NUL-terminated and raw is a valid output pointer.
        if unsafe { CredReadW(target.as_ptr(), CRED_TYPE_GENERIC, 0, &mut raw) } == 0 {
            // SAFETY: read immediately after the failed call on the same thread.
            return if unsafe { GetLastError() } == ERROR_NOT_FOUND {
                Ok(None)
            } else {
                Err(std::io::Error::last_os_error().into())
            };
        }
        if raw.is_null() {
            return Err(PlatformError::Other(
                "Credential Manager returned no credential".into(),
            ));
        }
        let credential = Credential(raw);
        // SAFETY: the guard owns a successful CredReadW result.
        let value = unsafe { &*credential.0 };
        let len = value.CredentialBlobSize as usize;
        if len == 0 {
            return Ok(Some(String::new()));
        }
        if value.CredentialBlob.is_null() || len > isize::MAX as usize {
            return Err(PlatformError::Other("Invalid credential blob".into()));
        }
        // SAFETY: Credential Manager provides CredentialBlobSize initialized bytes.
        let blob = unsafe { std::slice::from_raw_parts(value.CredentialBlob, len) };
        let text = std::str::from_utf8(blob)
            .map_err(|_| PlatformError::Other("Credential is not UTF-8".into()))?;
        Ok(Some(text.to_owned()))
    }
    fn delete_token(&self, account_id: Uuid) -> Result<(), PlatformError> {
        let target = to_wide_null(&credential_target_name(account_id));
        // SAFETY: target is a valid NUL-terminated UTF-16 string.
        if unsafe { CredDeleteW(target.as_ptr(), CRED_TYPE_GENERIC, 0) } == 0 {
            // SAFETY: read immediately after the failed call on the same thread.
            return if unsafe { GetLastError() } == ERROR_NOT_FOUND {
                Ok(())
            } else {
                Err(std::io::Error::last_os_error().into())
            };
        }
        Ok(())
    }
}
