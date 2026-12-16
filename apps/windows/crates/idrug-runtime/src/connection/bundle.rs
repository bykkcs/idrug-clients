use super::{ConnectionError, Result};
use sha2::{Digest, Sha256};
#[cfg(windows)]
use std::{
    collections::HashMap,
    sync::{Arc, Mutex},
};
use std::{
    fs::{self, File, OpenOptions},
    io::Read,
    path::{Path, PathBuf},
    time::Duration,
};

const PINNED_FILES: [(&str, &str); 5] = [
    ("VpnBroker.exe", "/brokerSha256"),
    ("xray.exe", "/xray/sha256"),
    ("wintun.dll", "/wintunSha256"),
    ("geoip.dat", "/geoipSha256"),
    ("geosite.dat", "/geositeSha256"),
];

// A timestamp and length do not establish file identity. Reuse a digest
// only while the same Windows file is pinned read-only, including across
// latency checks and profile switches. The installer releases pins on exit.
#[cfg(windows)]
#[derive(Default, Debug)]
struct Verified {
    directory: Option<File>,
    files: HashMap<String, File>,
}

#[derive(Clone, Debug)]
pub struct CoreBundle {
    pub(crate) root: PathBuf,
    #[cfg(windows)]
    pinned: Arc<Mutex<Verified>>,
}
#[cfg(windows)]
fn require_local_disk(root: &Path) -> Result<()> {
    use std::path::{Component, Prefix};
    if let Some(Component::Prefix(prefix)) = root.components().next() {
        if matches!(prefix.kind(), Prefix::UNC(..) | Prefix::VerbatimUNC(..)) {
            return Err(ConnectionError::NetworkFolder);
        }
    }
    Ok(())
}

impl CoreBundle {
    pub fn new(root: PathBuf) -> Result<Self> {
        #[cfg(windows)]
        require_local_disk(&root)?;
        let root = root
            .canonicalize()
            .map_err(|_| ConnectionError::Integrity)?;
        #[cfg(windows)]
        require_local_disk(&root)?;
        Ok(Self {
            #[cfg(windows)]
            pinned: Arc::default(),
            root,
        })
    }
    pub fn discover() -> Result<Self> {
        let exe = std::env::current_exe().map_err(|_| ConnectionError::Integrity)?;
        Self::new(
            exe.parent()
                .ok_or(ConnectionError::Integrity)?
                .join("cores"),
        )
    }
    pub(crate) fn path(&self, name: &str) -> PathBuf {
        self.root.join(name)
    }
    pub fn verify(&self) -> Result<()> {
        self.verify_files(&PINNED_FILES)
    }
    // The installer can reuse individually verified files across GUI upgrades.
    // Bit positions are part of the installer/runtime contract (core-files.nsh).
    pub fn installer_reuse_mask(&self) -> u8 {
        PINNED_FILES
            .iter()
            .enumerate()
            .fold(0, |mask, (index, file)| {
                if self.verify_files(std::slice::from_ref(file)).is_ok() {
                    mask | (1 << index)
                } else {
                    mask
                }
            })
    }
    #[cfg(windows)]
    pub(super) fn verify_tun_files(&self) -> Result<()> {
        self.verify_files(&[
            ("xray.exe", "/xray/sha256"),
            ("wintun.dll", "/wintunSha256"),
        ])
    }
    fn verify_files(&self, files: &[(&str, &str)]) -> Result<()> {
        let manifest: serde_json::Value =
            serde_json::from_str(include_str!("../../../../resources/windows-cores.json"))
                .map_err(|_| ConnectionError::Integrity)?;
        #[cfg(windows)]
        let mut pinned = self.pinned.lock().map_err(|_| ConnectionError::Integrity)?;
        #[cfg(windows)]
        if pinned.directory.is_none() {
            pinned.directory = Some(pin_directory(&self.root)?);
        }
        for &(name, key) in files {
            #[cfg(windows)]
            if pinned.files.contains_key(name) {
                continue;
            }
            let expected = manifest
                .pointer(key)
                .and_then(|v| v.as_str())
                .ok_or(ConnectionError::Integrity)?;
            let handle = verify_file(&self.path(name), expected)?;
            #[cfg(windows)]
            pinned.files.insert(name.to_owned(), handle);
            #[cfg(not(windows))]
            drop(handle);
        }
        Ok(())
    }
}

fn link_like(meta: &fs::Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        use windows_sys::Win32::Storage::FileSystem::FILE_ATTRIBUTE_REPARSE_POINT;
        if meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT != 0 {
            return true;
        }
    }
    meta.file_type().is_symlink()
}

#[cfg(windows)]
fn pin_directory(path: &Path) -> Result<File> {
    use std::os::windows::fs::OpenOptionsExt;
    use windows_sys::Win32::Storage::FileSystem::*;
    let dir = OpenOptions::new()
        .read(true)
        .share_mode(FILE_SHARE_READ | FILE_SHARE_WRITE)
        .custom_flags(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT)
        .open(path)
        .map_err(|_| ConnectionError::Integrity)?;
    let meta = dir.metadata().map_err(|_| ConnectionError::Integrity)?;
    if !meta.is_dir() || link_like(&meta) {
        return Err(ConnectionError::Integrity);
    }
    Ok(dir)
}

pub(super) fn verify_file(path: &Path, expected: &str) -> Result<File> {
    let metadata = path
        .symlink_metadata()
        .map_err(|_| ConnectionError::Integrity)?;
    if link_like(&metadata) || !metadata.is_file() {
        return Err(ConnectionError::Integrity);
    }
    let mut options = OpenOptions::new();
    options.read(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        use windows_sys::Win32::Storage::FileSystem::*;
        options
            .share_mode(FILE_SHARE_READ)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT | FILE_FLAG_SEQUENTIAL_SCAN);
    }
    let mut file = options.open(path).map_err(|_| ConnectionError::Integrity)?;
    let meta = file.metadata().map_err(|_| ConnectionError::Integrity)?;
    if !meta.is_file() || link_like(&meta) {
        return Err(ConnectionError::Integrity);
    }
    let mut hash = Sha256::new();
    let mut buf = [0; 65536];
    loop {
        let n = file
            .read(&mut buf)
            .map_err(|_| ConnectionError::Integrity)?;
        if n == 0 {
            break;
        }
        hash.update(&buf[..n]);
    }
    if format!("{:x}", hash.finalize()) != expected {
        return Err(ConnectionError::Integrity);
    }
    Ok(file)
}

const LEASE: &str = ".idrug-session-v1";
const CONFIGS: [&str; 3] = ["core.json", "profile.json", "tun.json"];
const MAX_AGE: Duration = Duration::from_secs(24 * 60 * 60);

pub(crate) struct WorkDir {
    pub path: PathBuf,
    lease: Option<File>,
}
impl WorkDir {
    pub fn create(root: &Path) -> Result<Self> {
        std::fs::create_dir_all(root).map_err(|_| ConnectionError::Storage)?;
        let mut random = [0; 16];
        getrandom::fill(&mut random).map_err(|_| ConnectionError::Random)?;
        let id = random
            .iter()
            .map(|v| format!("{v:02x}"))
            .collect::<String>();
        let path = root.join(format!("session-{id}"));
        let builder = std::fs::DirBuilder::new();
        #[cfg(unix)]
        {
            use std::os::unix::fs::DirBuilderExt;
            let mut permissions = builder;
            permissions.mode(0o700);
            permissions
                .create(&path)
                .map_err(|_| ConnectionError::Storage)?;
        }
        #[cfg(windows)]
        builder
            .create(&path)
            .map_err(|_| ConnectionError::Storage)?;
        #[cfg(windows)]
        private_windows_directory(&path)?;
        Self::from_private(path)
    }

    pub(super) fn from_private(path: PathBuf) -> Result<Self> {
        let lease = OpenOptions::new()
            .read(true)
            .write(true)
            .create_new(true)
            .open(path.join(LEASE))
            .map_err(|_| ConnectionError::Storage)?;
        lease.try_lock().map_err(|_| ConnectionError::Storage)?;
        Ok(Self {
            path,
            lease: Some(lease),
        })
    }

    pub fn write(&self, name: &str, document: &serde_json::Value) -> Result<PathBuf> {
        let bytes = zeroize::Zeroizing::new(
            serde_json::to_vec(document).map_err(|_| ConnectionError::Config)?,
        );
        self.write_bytes(name, &bytes)
    }

    pub fn write_bytes(&self, name: &str, bytes: &[u8]) -> Result<PathBuf> {
        use std::io::Write;
        if !CONFIGS.contains(&name) {
            return Err(ConnectionError::Storage);
        }
        let path = self.path.join(name);
        let mut options = OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            options.mode(0o600);
        }
        let mut file = options.open(&path).map_err(|_| ConnectionError::Storage)?;
        // The worker needs visibility after close, never crash durability for
        // ephemeral plaintext. Persistent account storage is flushed separately.
        file.write_all(bytes)
            .map_err(|_| ConnectionError::Storage)?;
        Ok(path)
    }

    pub(super) fn remove_config(&self, name: &str) -> bool {
        CONFIGS.contains(&name) && remove_file(&self.path.join(name))
    }

    /// Only reclaim private session directories created by this release.
    /// No legacy directory or unknown entry is ever recursively removed.
    pub(super) fn prune(root: &Path, allowed: impl Fn(&Path) -> bool) {
        Self::prune_older_than(root, MAX_AGE, allowed);
    }

    fn prune_older_than(root: &Path, age: Duration, allowed: impl Fn(&Path) -> bool) {
        if !root
            .symlink_metadata()
            .is_ok_and(|m| m.is_dir() && !link_like(&m))
        {
            return;
        }
        let Ok(dirs) = fs::read_dir(root) else {
            return;
        };
        for dir in dirs.flatten() {
            let path = dir.path();
            let id_ok = dir
                .file_name()
                .to_str()
                .and_then(|s| s.strip_prefix("session-"))
                .is_some_and(|id| id.len() == 32 && id.bytes().all(|b| b.is_ascii_hexdigit()));
            if !id_ok
                || !path
                    .symlink_metadata()
                    .is_ok_and(|m| m.is_dir() && !link_like(&m))
                || !allowed(&path)
            {
                continue;
            }
            let marker = path.join(LEASE);
            let Ok(meta) = marker.symlink_metadata() else {
                continue;
            };
            if !meta.is_file()
                || link_like(&meta)
                || meta.len() != 0
                || !meta
                    .modified()
                    .is_ok_and(|t| t.elapsed().is_ok_and(|elapsed| elapsed >= age))
            {
                continue;
            }
            let Ok(lease) = OpenOptions::new().read(true).write(true).open(marker) else {
                continue;
            };
            if lease.try_lock().is_err() {
                continue;
            }
            let Ok(entries) = fs::read_dir(&path) else {
                continue;
            };
            if !entries.into_iter().all(|e| {
                e.is_ok_and(|e| {
                    e.file_name()
                        .to_str()
                        .is_some_and(|s| s == LEASE || CONFIGS.contains(&s))
                        && e.path()
                            .symlink_metadata()
                            .is_ok_and(|m| m.is_file() && !link_like(&m))
                })
            }) {
                continue;
            }
            drop(Self {
                path,
                lease: Some(lease),
            });
        }
    }
}

fn remove_file(path: &Path) -> bool {
    match fs::remove_file(path) {
        Ok(()) => true,
        Err(e) => e.kind() == std::io::ErrorKind::NotFound,
    }
}

impl Drop for WorkDir {
    fn drop(&mut self) {
        if !self
            .path
            .symlink_metadata()
            .is_ok_and(|m| m.is_dir() && !link_like(&m))
        {
            return;
        }
        for retry in 0..3 {
            let mut clean = true;
            for name in CONFIGS {
                clean &= self.remove_config(name);
            }
            if clean {
                drop(self.lease.take());
                if remove_file(&self.path.join(LEASE)) {
                    let _ = fs::remove_dir(&self.path);
                }
                return;
            }
            if retry < 2 {
                std::thread::sleep(Duration::from_millis(15));
            }
        }
        crate::diagnostics::event(
            "warn",
            "connection",
            "session_cleanup_pending",
            serde_json::json!({}),
        );
    }
}

#[cfg(windows)]
fn private_windows_directory(path: &Path) -> Result<()> {
    use std::{
        os::windows::ffi::OsStrExt,
        ptr::{null, null_mut},
    };
    use windows_sys::Win32::{
        Foundation::{CloseHandle, LocalFree},
        Security::{Authorization::*, *},
        System::Threading::*,
    };
    unsafe {
        let mut token = null_mut();
        if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0 {
            return Err(ConnectionError::Storage);
        }
        let mut size = 0;
        GetTokenInformation(token, TokenUser, null_mut(), 0, &mut size);
        let mut storage = vec![0usize; (size as usize).div_ceil(std::mem::size_of::<usize>())];
        if GetTokenInformation(
            token,
            TokenUser,
            storage.as_mut_ptr().cast(),
            size,
            &mut size,
        ) == 0
        {
            CloseHandle(token);
            return Err(ConnectionError::Storage);
        }
        CloseHandle(token);
        let user = &*(storage.as_ptr().cast::<TOKEN_USER>());
        let mut sid = null_mut();
        if ConvertSidToStringSidW(user.User.Sid, &mut sid) == 0 {
            return Err(ConnectionError::Storage);
        }
        let mut len = 0;
        while *sid.add(len) != 0 {
            len += 1;
        }
        let sid_text = String::from_utf16_lossy(std::slice::from_raw_parts(sid, len));
        LocalFree(sid.cast());
        let sddl = format!("D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;{sid_text})")
            .encode_utf16()
            .chain(Some(0))
            .collect::<Vec<_>>();
        let mut sd = null_mut();
        if ConvertStringSecurityDescriptorToSecurityDescriptorW(
            sddl.as_ptr(),
            SDDL_REVISION_1,
            &mut sd,
            null_mut(),
        ) == 0
        {
            return Err(ConnectionError::Storage);
        }
        let mut dacl = null_mut();
        let mut present = 0;
        let mut defaulted = 0;
        let ok = GetSecurityDescriptorDacl(sd, &mut present, &mut dacl, &mut defaulted);
        let name = path
            .as_os_str()
            .encode_wide()
            .chain(Some(0))
            .collect::<Vec<_>>();
        let result = if ok != 0 {
            SetNamedSecurityInfoW(
                name.as_ptr(),
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
                null_mut(),
                null_mut(),
                dacl,
                null(),
            )
        } else {
            1
        };
        LocalFree(sd);
        if result != 0 {
            return Err(ConnectionError::Storage);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_closed_marked_sessions_with_known_files_can_be_reclaimed() {
        let root = WorkDir::create(&std::env::temp_dir()).unwrap();
        let mut current = WorkDir::create(&root.path).unwrap();
        let profile = current.write_bytes("profile.json", b"test").unwrap();
        assert!(current.write_bytes("../config", b"test").is_err());
        assert!(current.write_bytes("profile.json", b"overwrite").is_err());
        WorkDir::prune_older_than(&root.path, Duration::ZERO, |_| true);
        assert!(profile.exists());
        drop(current.lease.take());
        WorkDir::prune(&root.path, |_| true);
        assert!(profile.exists());
        let other = current.path.join("unrelated");
        fs::write(&other, b"other").unwrap();
        WorkDir::prune_older_than(&root.path, Duration::ZERO, |_| true);
        assert!(other.exists() && profile.exists());
        fs::remove_file(other).unwrap();
        WorkDir::prune_older_than(&root.path, Duration::ZERO, |_| false);
        assert!(profile.exists());
        WorkDir::prune_older_than(&root.path, Duration::ZERO, |_| true);
        assert!(!current.path.exists());
        let legacy = root.path.join(format!("session-{}", "b".repeat(32)));
        fs::create_dir(&legacy).unwrap();
        fs::write(legacy.join("profile.json"), b"legacy").unwrap();
        WorkDir::prune_older_than(&root.path, Duration::ZERO, |_| true);
        assert!(legacy.join("profile.json").is_file());
        fs::remove_file(legacy.join("profile.json")).unwrap();
        fs::remove_dir(legacy).unwrap();
    }

    #[test]
    #[cfg(windows)]
    fn reject_unc_before_accessing_the_network() {
        for p in [r"\\server\share\cores", r"\\?\UNC\server\folder\cores"] {
            assert_eq!(
                require_local_disk(Path::new(p)),
                Err(ConnectionError::NetworkFolder)
            );
        }
        for p in [r"C:\Папка\cores", r"\\?\D:\cores"] {
            require_local_disk(Path::new(p)).unwrap();
        }
    }

    #[test]
    fn validation_never_reuses_metadata_after_handle_release() {
        let root = WorkDir::create(&std::env::temp_dir()).unwrap();
        let path = root.write_bytes("core.json", b"abcd").unwrap();
        let expected = format!("{:x}", Sha256::digest(b"abcd"));
        let time = path.metadata().unwrap().modified().unwrap();
        let handle = verify_file(&path, &expected).unwrap();
        #[cfg(windows)]
        assert!(fs::write(&path, b"wxyz").is_err());
        drop(handle);
        fs::write(&path, b"wxyz").unwrap();
        File::options()
            .write(true)
            .open(&path)
            .unwrap()
            .set_modified(time)
            .unwrap();
        assert!(matches!(
            verify_file(&path, &expected),
            Err(ConnectionError::Integrity)
        ));
    }
}
