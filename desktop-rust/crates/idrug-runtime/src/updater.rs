//! Dedicated Rust channel, detached Ed25519 manifests and streamed SHA-256 checks.
//! The old Electron feed is never accepted as a native update.
use crate::http::{HttpError, Method, Request, Transport};
use base64::{engine::general_purpose::STANDARD, Engine};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    time::Duration,
};
use thiserror::Error;
use tokio::io::AsyncWriteExt;
const FEED: &str = "https://idrug.pw/downloads/windows-rust/latest.json";
const KEY: &[u8] = include_bytes!("../../../resources/update-public-key.bin");
#[derive(Debug, Error)]
pub enum UpdateError {
    #[error("Канал обновлений ещё не опубликован")]
    Unpublished,
    #[error("Не удалось проверить подпись обновления")]
    Signature,
    #[error("Некорректные данные обновления")]
    Invalid,
    #[error("Не удалось скачать обновление или истёк таймаут")]
    Network,
    #[error("Контрольная сумма обновления не совпала")]
    Integrity,
    #[error("Не удалось сохранить или запустить обновление")]
    Storage,
    #[error(transparent)]
    Http(#[from] HttpError),
}
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Envelope {
    payload: String,
    signature: String,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Update {
    pub version: String,
    pub url: String,
    pub sha256: String,
    pub size: u64,
    pub product: String,
    pub channel: String,
    #[serde(skip)]
    proof: Vec<u8>,
}
impl Update {
    fn validate(&self) -> Result<(), UpdateError> {
        version(&self.version)?;
        let url = url::Url::parse(&self.url).map_err(|_| UpdateError::Invalid)?;
        if !matches!(self.product.as_str(), "iDRUG Connections" | "iDRUG Connections Rust")
            || self.channel != "stable"
            || self.size == 0
            || self.size > 256 * 1024 * 1024
            || self.sha256.len() != 64
            || !self.sha256.bytes().all(|b| b.is_ascii_hexdigit())
            || url.scheme() != "https"
            || url.host_str() != Some("idrug.pw")
            || url.port().is_some_and(|p| p != 443)
            || !url.username().is_empty()
            || url.password().is_some()
            || url.query().is_some()
            || url.fragment().is_some()
            || (url.path()
                != format!(
                    "/downloads/windows/iDRUG-Setup-{}.exe",
                    self.version
                )
                && url.path()
                    != format!(
                        "/downloads/windows-rust/iDRUG-Rust-Setup-{}.exe",
                        self.version
                    ))
        {
            return Err(UpdateError::Invalid);
        }
        Ok(())
    }
}
fn version(value: &str) -> Result<[u32; 3], UpdateError> {
    let parts = value.split('.').collect::<Vec<_>>();
    if parts.len() != 3 || value.len() > 40 {
        return Err(UpdateError::Invalid);
    }
    let mut out = [0; 3];
    for (i, p) in parts.into_iter().enumerate() {
        if p.is_empty()
            || !p.bytes().all(|b| b.is_ascii_digit())
            || (p.len() > 1 && p.starts_with('0'))
        {
            return Err(UpdateError::Invalid);
        }
        out[i] = p.parse().map_err(|_| UpdateError::Invalid)?;
    }
    Ok(out)
}
pub fn verify_manifest(bytes: &[u8]) -> Result<Update, UpdateError> {
    verify_with(bytes, KEY)
}
fn verify_with(bytes: &[u8], key: &[u8]) -> Result<Update, UpdateError> {
    if bytes.len() > 32768 {
        return Err(UpdateError::Invalid);
    }
    let envelope: Envelope = serde_json::from_slice(bytes).map_err(|_| UpdateError::Invalid)?;
    let payload = STANDARD
        .decode(envelope.payload)
        .map_err(|_| UpdateError::Signature)?;
    let signature = STANDARD
        .decode(envelope.signature)
        .map_err(|_| UpdateError::Signature)?;
    ring::signature::UnparsedPublicKey::new(&ring::signature::ED25519, key)
        .verify(&payload, &signature)
        .map_err(|_| UpdateError::Signature)?;
    let mut update: Update = serde_json::from_slice(&payload).map_err(|_| UpdateError::Invalid)?;
    update.validate()?;
    update.proof = bytes.to_vec();
    Ok(update)
}
pub async fn check(transport: &dyn Transport) -> Result<Option<Update>, UpdateError> {
    let reply = transport
        .execute(Request {
            url: url::Url::parse(FEED).map_err(|_| UpdateError::Invalid)?,
            method: Method::Get,
            headers: BTreeMap::from([("Cache-Control".into(), "no-cache".into())]),
            body: None,
            timeout: Duration::from_secs(20),
            limit: 32768,
        })
        .await?;
    if reply.status == 404
        || !reply
            .content_type
            .to_lowercase()
            .contains("application/json")
    {
        return Err(UpdateError::Unpublished);
    }
    if reply.status != 200 {
        return Err(UpdateError::Network);
    }
    let update = verify_manifest(&reply.body)?;
    if version(&update.version)? > version(env!("CARGO_PKG_VERSION"))? {
        Ok(Some(update))
    } else {
        Ok(None)
    }
}

pub struct Download {
    update: Update,
    path: PathBuf,
}
impl Download {
    pub fn version(&self) -> &str {
        &self.update.version
    }
}
pub async fn download(update: Update, root: &Path) -> Result<Download, UpdateError> {
    let trusted = verify_manifest(&update.proof)?;
    if serde_json::to_vec(&trusted).map_err(|_| UpdateError::Invalid)?
        != serde_json::to_vec(&update).map_err(|_| UpdateError::Invalid)?
    {
        return Err(UpdateError::Signature);
    }
    update.validate()?;
    tokio::fs::create_dir_all(root)
        .await
        .map_err(|_| UpdateError::Storage)?;
    let path = root.join(format!("iDRUG-Setup-{}.exe", update.version));
    if path.exists() {
        if verify_file(&path, &update).await.is_ok() {
            return Ok(Download { update, path });
        }
        return Err(UpdateError::Integrity);
    }
    let temporary = root.join(format!("iDRUG-Setup-{}.partial", update.version));
    let _ = rustls::crypto::ring::default_provider().install_default();
    let client = reqwest::Client::builder()
        .https_only(true)
        .no_proxy()
        .redirect(reqwest::redirect::Policy::none())
        .connect_timeout(Duration::from_secs(10))
        .timeout(Duration::from_secs(600))
        .build()
        .map_err(|_| UpdateError::Network)?;
    let result = async {
        let mut response = client
            .get(&update.url)
            .send()
            .await
            .map_err(|_| UpdateError::Network)?;
        if !response.status().is_success()
            || response.content_length().is_some_and(|n| n != update.size)
        {
            return Err(UpdateError::Network);
        }
        let mut file = tokio::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&temporary)
            .await
            .map_err(|_| UpdateError::Storage)?;
        let mut count = 0u64;
        let mut hash = Sha256::new();
        while let Some(chunk) = response.chunk().await.map_err(|_| UpdateError::Network)? {
            count = count
                .checked_add(chunk.len() as u64)
                .ok_or(UpdateError::Integrity)?;
            if count > update.size {
                return Err(UpdateError::Integrity);
            }
            hash.update(&chunk);
            file.write_all(&chunk)
                .await
                .map_err(|_| UpdateError::Storage)?;
        }
        file.sync_all().await.map_err(|_| UpdateError::Storage)?;
        drop(file);
        if count != update.size || format!("{:x}", hash.finalize()) != update.sha256.to_lowercase()
        {
            return Err(UpdateError::Integrity);
        }
        tokio::fs::rename(&temporary, &path)
            .await
            .map_err(|_| UpdateError::Storage)?;
        Ok(())
    }
    .await;
    if result.is_err() {
        let _ = tokio::fs::remove_file(&temporary).await;
    }
    result?;
    Ok(Download { update, path })
}
async fn verify_file(path: &Path, update: &Update) -> Result<(), UpdateError> {
    use tokio::io::AsyncReadExt;
    let mut file = tokio::fs::File::open(path)
        .await
        .map_err(|_| UpdateError::Storage)?;
    if file
        .metadata()
        .await
        .map_err(|_| UpdateError::Storage)?
        .len()
        != update.size
    {
        return Err(UpdateError::Integrity);
    }
    let mut hash = Sha256::new();
    let mut buffer = [0; 65536];
    loop {
        let n = file
            .read(&mut buffer)
            .await
            .map_err(|_| UpdateError::Storage)?;
        if n == 0 {
            break;
        }
        hash.update(&buffer[..n]);
    }
    if format!("{:x}", hash.finalize()) != update.sha256.to_lowercase() {
        return Err(UpdateError::Integrity);
    }
    Ok(())
}
pub async fn install(download: &Download) -> Result<(), UpdateError> {
    verify_file(&download.path, &download.update).await?;
    #[cfg(windows)]
    {
        std::process::Command::new(&download.path)
            .spawn()
            .map_err(|_| UpdateError::Storage)?;
        Ok(())
    }
    #[cfg(not(windows))]
    {
        Err(UpdateError::Storage)
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use ring::signature::KeyPair;
    fn fixture() -> (Vec<u8>, Vec<u8>) {
        let random = ring::rand::SystemRandom::new();
        let key = ring::signature::Ed25519KeyPair::generate_pkcs8(&random).unwrap();
        let key = ring::signature::Ed25519KeyPair::from_pkcs8(key.as_ref()).unwrap();
        let payload=serde_json::to_vec(&serde_json::json!({"version":"0.2.0","url":"https://idrug.pw/downloads/windows/iDRUG-Setup-0.2.0.exe","sha256":"a".repeat(64),"size":100,"product":"iDRUG Connections","channel":"stable"})).unwrap();
        let envelope=serde_json::to_vec(&serde_json::json!({"payload":STANDARD.encode(&payload),"signature":STANDARD.encode(key.sign(&payload).as_ref())})).unwrap();
        (envelope, key.public_key().as_ref().to_vec())
    }
    #[test]
    fn verifies_detached_signature_and_rejects_tampering() {
        let (bytes, key) = fixture();
        assert_eq!(verify_with(&bytes, &key).unwrap().version, "0.2.0");
        let mut changed: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
        changed["payload"] = serde_json::json!(STANDARD.encode(b"different"));
        assert!(verify_with(&serde_json::to_vec(&changed).unwrap(), &key).is_err());
        assert!(verify_with(&bytes, &[0; 32]).is_err());
    }
    #[test]
    fn rejects_electron_artifact_urls_and_invalid_versions() {
        let (bytes, key) = fixture();
        let mut update = verify_with(&bytes, &key).unwrap();
        update.url = "https://idrug.pw/downloads/updates/iDRUG-Connections.exe".into();
        assert!(update.validate().is_err());
        assert!(version("0.1.0;run").is_err());
        assert!(version("01.2.3").is_err());
        assert!(version("0.2.0").unwrap() > version("0.1.9").unwrap());
    }
}

#[derive(Default)]
pub struct Updater {
    candidate: Option<Update>,
    downloaded: Option<Download>,
}
impl Updater {
    pub async fn check(
        &mut self,
        transport: &dyn Transport,
    ) -> Result<Option<String>, UpdateError> {
        self.candidate = check(transport).await?;
        Ok(self.candidate.as_ref().map(|v| v.version.clone()))
    }
    pub async fn download(&mut self, root: &Path) -> Result<String, UpdateError> {
        let candidate = self.candidate.clone().ok_or(UpdateError::Invalid)?;
        let file = download(candidate, root).await?;
        let version = file.version().to_owned();
        self.downloaded = Some(file);
        Ok(version)
    }
    pub async fn install(&mut self) -> Result<(), UpdateError> {
        install(self.downloaded.as_ref().ok_or(UpdateError::Invalid)?).await
    }
}
