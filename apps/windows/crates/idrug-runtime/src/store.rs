//! Transactional settings. Cipher errors preserve opaque blobs rather than
//! silently replacing credentials with empty/default values.
use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::{Map, Value};
use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{self, OpenOptions},
    io::{Read, Write},
    path::{Path, PathBuf},
    sync::Arc,
};
use thiserror::Error;
use zeroize::Zeroizing;

const MAX_STORE: usize = 96 * 1024 * 1024;

#[derive(Debug, Error)]
pub enum StoreError {
    #[error("Защищённое хранилище Windows недоступно")]
    Crypto,
    #[error("Не удалось прочитать или записать настройки")]
    Io,
    #[error("Некорректный формат или размер хранилища")]
    Format,
}
pub trait Cipher: Send + Sync {
    fn seal(&self, plain: &[u8]) -> Result<Vec<u8>, StoreError>;
    fn open(&self, sealed: &[u8]) -> Result<Zeroizing<Vec<u8>>, StoreError>;
}

pub struct Dpapi;

/// Compatibility for this application's former Electron profile only. The
/// current store is always written using DPAPI; the old directory is read-only.
pub struct ElectronMigrationCipher {
    dpapi: Dpapi,
    key: Option<Zeroizing<Vec<u8>>>,
}
impl ElectronMigrationCipher {
    pub fn from_idrug_profile(app_data: &Path) -> Self {
        let key = (|| {
            let state = read_document(&app_data.join("idrug-connections-pc/Local State")).ok()?;
            let encoded = state.pointer("/os_crypt/encrypted_key")?.as_str()?;
            let bytes = STANDARD.decode(encoded).ok()?;
            let raw = bytes.strip_prefix(b"DPAPI")?;
            let key = Dpapi.open(raw).ok()?;
            (key.len() == 32).then_some(key)
        })();
        Self { dpapi: Dpapi, key }
    }
}
impl Cipher for ElectronMigrationCipher {
    fn seal(&self, p: &[u8]) -> Result<Vec<u8>, StoreError> {
        self.dpapi.seal(p)
    }
    fn open(&self, sealed: &[u8]) -> Result<Zeroizing<Vec<u8>>, StoreError> {
        if sealed.starts_with(b"v10") {
            decrypt_electron_v10(sealed, self.key.as_ref().ok_or(StoreError::Crypto)?)
        } else {
            self.dpapi.open(sealed)
        }
    }
}
fn decrypt_electron_v10(sealed: &[u8], key: &[u8]) -> Result<Zeroizing<Vec<u8>>, StoreError> {
    use ring::aead::{self, Aad, LessSafeKey, Nonce, UnboundKey};
    if key.len() != 32 || sealed.len() < 3 + 12 + 16 || !sealed.starts_with(b"v10") {
        return Err(StoreError::Crypto);
    }
    let key =
        LessSafeKey::new(UnboundKey::new(&aead::AES_256_GCM, key).map_err(|_| StoreError::Crypto)?);
    let nonce = Nonce::try_assume_unique_for_key(&sealed[3..15]).map_err(|_| StoreError::Crypto)?;
    let mut buffer = Zeroizing::new(sealed[15..].to_vec());
    let size = key
        .open_in_place(nonce, Aad::empty(), &mut buffer)
        .map_err(|_| StoreError::Crypto)?
        .len();
    buffer.truncate(size);
    Ok(buffer)
}
#[cfg(not(windows))]
impl Cipher for Dpapi {
    fn seal(&self, _: &[u8]) -> Result<Vec<u8>, StoreError> {
        Err(StoreError::Crypto)
    }
    fn open(&self, _: &[u8]) -> Result<Zeroizing<Vec<u8>>, StoreError> {
        Err(StoreError::Crypto)
    }
}
#[cfg(windows)]
impl Cipher for Dpapi {
    fn seal(&self, plain: &[u8]) -> Result<Vec<u8>, StoreError> {
        use windows_sys::Win32::{Foundation::LocalFree, Security::Cryptography::*};
        if plain.len() > MAX_STORE {
            return Err(StoreError::Format);
        }
        let input = CRYPT_INTEGER_BLOB {
            cbData: plain.len() as u32,
            pbData: plain.as_ptr().cast_mut(),
        };
        let mut out = CRYPT_INTEGER_BLOB {
            cbData: 0,
            pbData: std::ptr::null_mut(),
        };
        let ok = unsafe {
            CryptProtectData(
                &input,
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut out,
            )
        };
        if ok == 0 {
            return Err(StoreError::Crypto);
        }
        let sealed =
            unsafe { std::slice::from_raw_parts(out.pbData, out.cbData as usize) }.to_vec();
        unsafe {
            LocalFree(out.pbData.cast());
        }
        Ok(sealed)
    }
    fn open(&self, sealed: &[u8]) -> Result<Zeroizing<Vec<u8>>, StoreError> {
        use windows_sys::Win32::{Foundation::LocalFree, Security::Cryptography::*};
        if sealed.len() > MAX_STORE {
            return Err(StoreError::Format);
        }
        let input = CRYPT_INTEGER_BLOB {
            cbData: sealed.len() as u32,
            pbData: sealed.as_ptr().cast_mut(),
        };
        let mut out = CRYPT_INTEGER_BLOB {
            cbData: 0,
            pbData: std::ptr::null_mut(),
        };
        let ok = unsafe {
            CryptUnprotectData(
                &input,
                std::ptr::null_mut(),
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
                CRYPTPROTECT_UI_FORBIDDEN,
                &mut out,
            )
        };
        if ok == 0 {
            return Err(StoreError::Crypto);
        }
        let plain = Zeroizing::new(
            unsafe { std::slice::from_raw_parts(out.pbData, out.cbData as usize) }.to_vec(),
        );
        // Wipe the Win32 allocation as well as owning the Rust copy securely.
        unsafe {
            std::ptr::write_bytes(out.pbData, 0, out.cbData as usize);
            LocalFree(out.pbData.cast());
        }
        Ok(plain)
    }
}

#[derive(Clone, Default)]
struct Data {
    plain: Map<String, Value>,
    secrets: BTreeMap<String, Arc<Zeroizing<Vec<u8>>>>,
    locked: Map<String, Value>,
}
pub struct Store {
    path: PathBuf,
    cipher: Arc<dyn Cipher>,
    sensitive: BTreeSet<String>,
    data: Data,
    pub recovered_backup: bool,
    pub backup_write_failed: bool,
    revision: u64,
}
impl Store {
    pub fn load(
        path: PathBuf,
        cipher: Arc<dyn Cipher>,
        sensitive: impl IntoIterator<Item = String>,
    ) -> Result<Self, StoreError> {
        let mut store = Self {
            path,
            cipher,
            sensitive: sensitive.into_iter().collect(),
            data: Data::default(),
            recovered_backup: false,
            backup_write_failed: false,
            revision: 0,
        };
        if !store.path.exists() {
            return Ok(store);
        }
        let raw = match read_document(&store.path) {
            Ok(v) => v,
            Err(_) => {
                store.recovered_backup = true;
                read_document(&backup(&store.path))?
            }
        };
        let values = raw
            .get("values")
            .filter(|v| v.is_object())
            .unwrap_or(&raw)
            .as_object()
            .ok_or(StoreError::Format)?;
        for (key, value) in values {
            if value.get("__secure").and_then(Value::as_u64).is_some() {
                let decoded = value
                    .get("data")
                    .and_then(Value::as_str)
                    .and_then(|s| STANDARD.decode(s).ok())
                    .ok_or(StoreError::Crypto)
                    .and_then(|v| store.cipher.open(&v));
                match decoded {
                    Ok(bytes) if serde_json::from_slice::<Value>(&bytes).is_ok() => {
                        store.data.secrets.insert(key.clone(), Arc::new(bytes));
                    }
                    _ => {
                        store.data.locked.insert(key.clone(), value.clone());
                    }
                }
            } else if store.sensitive.contains(key) && !value.is_null() {
                store.data.secrets.insert(
                    key.clone(),
                    Arc::new(Zeroizing::new(
                        serde_json::to_vec(value).map_err(|_| StoreError::Format)?,
                    )),
                );
            } else {
                store.data.plain.insert(key.clone(), value.clone());
            }
        }
        Ok(store)
    }
    pub fn revision(&self) -> u64 {
        self.revision
    }
    pub(crate) fn read_secret<T: serde::de::DeserializeOwned>(
        &self,
        key: &str,
    ) -> Result<Option<T>, StoreError> {
        self.data
            .secrets
            .get(key)
            .map(|v| serde_json::from_slice(v).map_err(|_| StoreError::Format))
            .transpose()
    }
    pub fn get(&self, key: &str) -> Option<Value> {
        if let Some(secret) = self.data.secrets.get(key) {
            return serde_json::from_slice(secret).ok();
        }
        self.data.plain.get(key).cloned()
    }
    pub fn is_locked(&self, key: &str) -> bool {
        self.data.locked.contains_key(key)
    }
    pub fn is_sensitive(&self, key: &str) -> bool {
        self.sensitive.contains(key)
    }
    pub fn locked_count(&self) -> usize {
        self.data.locked.len()
    }
    pub fn encryption_available(&self) -> bool {
        self.cipher.seal(b"iDRUG storage availability").is_ok()
    }
    pub fn migrate_to(
        &self,
        target: PathBuf,
        cipher: Arc<dyn Cipher>,
    ) -> Result<Store, StoreError> {
        if target == self.path || target.exists() {
            return Err(StoreError::Io);
        }
        let mut store = Self {
            path: target,
            cipher,
            sensitive: self.sensitive.clone(),
            data: Data::default(),
            recovered_backup: false,
            backup_write_failed: false,
            revision: 0,
        };
        store.commit(self.data.clone())?;
        Ok(store)
    }
    pub fn set_many(&mut self, values: BTreeMap<String, Value>) -> Result<(), StoreError> {
        self.transaction(values, &[])
    }
    pub fn transaction(
        &mut self,
        values: BTreeMap<String, Value>,
        remove: &[&str],
    ) -> Result<(), StoreError> {
        let mut next = self.data.clone();
        for key in remove {
            next.plain.remove(*key);
            next.secrets.remove(*key);
            next.locked.remove(*key);
        }
        for (key, value) in values {
            next.locked.remove(&key);
            next.secrets.remove(&key);
            next.plain.remove(&key);
            if self.sensitive.contains(&key) && !value.is_null() {
                next.secrets.insert(
                    key,
                    Arc::new(Zeroizing::new(
                        serde_json::to_vec(&value).map_err(|_| StoreError::Format)?,
                    )),
                );
            } else {
                next.plain.insert(key, value);
            }
        }
        self.commit(next)
    }
    pub fn remove(&mut self, keys: &[&str]) -> Result<(), StoreError> {
        let mut next = self.data.clone();
        for key in keys {
            next.plain.remove(*key);
            next.secrets.remove(*key);
            next.locked.remove(*key);
        }
        self.commit(next)
    }
    fn commit(&mut self, next: Data) -> Result<(), StoreError> {
        // Serialize borrowed settings and locked values directly. Cloning
        // the complete encrypted library here used to double peak memory on
        // selection changes. Preserve the existing DPAPI wire format.
        #[derive(serde::Serialize)]
        #[serde(untagged)]
        enum Entry<'a> {
            Existing(&'a Value),
            Sealed {
                __secure: u8,
                codec: &'static str,
                data: String,
            },
        }
        #[derive(serde::Serialize)]
        struct Document<'a> {
            version: u8,
            values: BTreeMap<&'a str, Entry<'a>>,
        }
        let mut values = BTreeMap::new();
        for (key, value) in next.plain.iter().chain(&next.locked) {
            values.insert(key.as_str(), Entry::Existing(value));
        }
        for (key, secret) in &next.secrets {
            let sealed = self.cipher.seal(secret)?;
            values.insert(
                key.as_str(),
                Entry::Sealed {
                    __secure: 2,
                    codec: "dpapi-user-v1",
                    data: STANDARD.encode(sealed),
                },
            );
        }
        let payload =
            serde_json::to_vec(&Document { version: 2, values }).map_err(|_| StoreError::Format)?;
        if payload.len() > MAX_STORE {
            return Err(StoreError::Format);
        }
        atomic_write(&self.path, &payload)?;
        self.data = next;
        self.revision = self
            .revision
            .checked_add(1)
            .expect("store revision exhausted");
        // Main-file replace is the commit point. A backup error must not roll
        // RAM back to state that no longer matches the committed main file.
        self.backup_write_failed = atomic_write(&backup(&self.path), &payload).is_err();
        Ok(())
    }
}

fn backup(path: &Path) -> PathBuf {
    let mut name = path.as_os_str().to_os_string();
    name.push(".bak");
    name.into()
}
fn read_document(path: &Path) -> Result<Value, StoreError> {
    let input = fs::File::open(path).map_err(|_| StoreError::Io)?;
    let mut bytes = vec![];
    input
        .take(MAX_STORE as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| StoreError::Io)?;
    if bytes.len() > MAX_STORE {
        return Err(StoreError::Format);
    }
    let value: Value = serde_json::from_slice(&bytes).map_err(|_| StoreError::Format)?;
    if !value.is_object()
        || value.get("version").is_some_and(|v| v.as_u64() != Some(2))
        || (value.get("version").is_some() && !value.get("values").is_some_and(Value::is_object))
    {
        return Err(StoreError::Format);
    }
    Ok(value)
}
pub(crate) fn atomic_write(path: &Path, bytes: &[u8]) -> Result<(), StoreError> {
    let parent = path.parent().ok_or(StoreError::Io)?;
    fs::create_dir_all(parent).map_err(|_| StoreError::Io)?;
    let mut random = [0u8; 8];
    getrandom::fill(&mut random).map_err(|_| StoreError::Crypto)?;
    let temporary = parent.join(format!(
        ".idrug-{}-{:x}.tmp",
        std::process::id(),
        u64::from_ne_bytes(random)
    ));
    let mut created = false;
    let result = (|| {
        let mut options = OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&temporary).map_err(|_| StoreError::Io)?;
        created = true;
        file.write_all(bytes).map_err(|_| StoreError::Io)?;
        file.sync_all().map_err(|_| StoreError::Io)?;
        drop(file);
        replace(&temporary, path)?;
        #[cfg(unix)]
        {
            if let Ok(directory) = fs::File::open(parent) {
                let _ = directory.sync_all();
            }
        }
        Ok(())
    })();
    if created && result.is_err() {
        let _ = fs::remove_file(&temporary);
    }
    result
}
#[cfg(not(windows))]
fn replace(from: &Path, to: &Path) -> Result<(), StoreError> {
    fs::rename(from, to).map_err(|_| StoreError::Io)
}
#[cfg(windows)]
fn replace(from: &Path, to: &Path) -> Result<(), StoreError> {
    use std::os::windows::ffi::OsStrExt;
    use windows_sys::Win32::Storage::FileSystem::{
        MoveFileExW, MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH,
    };
    let from: Vec<_> = from.as_os_str().encode_wide().chain(Some(0)).collect();
    let to: Vec<_> = to.as_os_str().encode_wide().chain(Some(0)).collect();
    if unsafe {
        MoveFileExW(
            from.as_ptr(),
            to.as_ptr(),
            MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
        )
    } == 0
    {
        Err(StoreError::Io)
    } else {
        Ok(())
    }
}

#[cfg(test)]
mod migration_tests {
    use super::*;
    #[test]
    fn electron_gcm_format_roundtrip_and_tampering() {
        use ring::aead::*;
        let key = [17u8; 32];
        let nonce = [4u8; 12];
        let mut data = b"{\"jwt\":\"test-only\"}".to_vec();
        LessSafeKey::new(UnboundKey::new(&AES_256_GCM, &key).unwrap())
            .seal_in_place_append_tag(Nonce::assume_unique_for_key(nonce), Aad::empty(), &mut data)
            .unwrap();
        let mut sealed = b"v10".to_vec();
        sealed.extend(nonce);
        sealed.extend(data);
        assert_eq!(
            &*decrypt_electron_v10(&sealed, &key).unwrap(),
            b"{\"jwt\":\"test-only\"}"
        );
        let end = sealed.len() - 1;
        sealed[end] ^= 1;
        assert!(decrypt_electron_v10(&sealed, &key).is_err());
    }
}
